import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowDown,
  ArrowUp,
  ChevronDown,
  ChevronRight,
  CircleCheck,
  CircleX,
  Clock,
  FolderX,
  GitBranch,
  GitMerge,
  GitPullRequest,
  GitPullRequestDraft,
  RefreshCw,
  TriangleAlert,
} from 'lucide-react';
import {
  relativeTime,
  type DiffScope,
  type FileChange,
  type GitStatus,
  type Id,
  type PullRequestChecks,
} from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { useIsMobile, useNow } from '../../lib/hooks.ts';
import { useProject, useWorkspace } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { AutoReview } from './AutoReview.tsx';
import { CommitBox } from './CommitBox.tsx';
import { DiffView } from './DiffView.tsx';
import { FileList } from './FileList.tsx';
import { FinishBox } from './FinishBox.tsx';
import { useBusy, useFileDiff, useGitStatus } from './hooks.ts';
import {
  countNotes,
  defaultScope,
  navOrder,
  pathsOf,
  pickSelection,
  plural,
  prTone,
  scopeHolding,
  scopeLists,
  shortHash,
  splitPath,
  stepNav,
  type ScopeLists,
} from './logic.ts';
import { NotesTray } from './NotesTray.tsx';
import { RecentCommits } from './RecentCommits.tsx';
import './review.css';

const NO_LISTS: ScopeLists = { working: [], staged: [], branch: [] };
const NO_NOTES: readonly never[] = [];

/** The scope a workspace was left on, for the rest of the visit. */
const scopeMemory = new Map<Id, DiffScope>();

const SCOPE_HINT: Record<DiffScope, string> = {
  working: 'Unstaged and untracked changes',
  staged: 'Changes staged for the next commit',
  branch: 'Everything on this branch since it left the base branch, uncommitted work included',
};

function PullRequestChip({ pr }: { pr: NonNullable<GitStatus['pullRequest']> }) {
  const tone = prTone(pr.state);
  const Icon = tone === 'draft' ? GitPullRequestDraft : tone === 'merged' ? GitMerge : GitPullRequest;
  const content = (
    <>
      <Icon size={11} aria-hidden="true" />#{pr.number}
    </>
  );
  const title = `${pr.title} (${pr.state.toLowerCase()})`;
  // The address comes from the server. Anything that is not a web link is shown but never opened.
  if (!/^https?:\/\//i.test(pr.url)) {
    return (
      <span className="tint-pill rv-pr" data-tone={tone} title={title}>
        {content}
      </span>
    );
  }
  return (
    <a
      className="tint-pill rv-pr"
      data-tone={tone}
      href={pr.url}
      target="_blank"
      rel="noreferrer noopener"
      title={title}
      aria-label={`Pull request ${pr.number}, ${pr.state.toLowerCase()}. Opens in a new tab`}
    >
      {content}
    </a>
  );
}

/** CI of the pull request as one quiet pill: "CI 3/4" with a tone. */
function ChecksChip({ checks }: { checks: PullRequestChecks }) {
  if (checks.state === 'none') return null;
  const label =
    checks.state === 'pending'
      ? `CI ${checks.passed + checks.failed}/${checks.total}`
      : checks.state === 'failing'
        ? `CI ${checks.failed} failed`
        : `CI ${checks.passed}/${checks.total}`;
  return (
    <span className="tint-pill rv-checks" data-state={checks.state} title={`${checks.passed} passed, ${checks.failed} failed, ${checks.pending} still running`}>
      {checks.state === 'passing' ? <CircleCheck size={11} aria-hidden="true" /> : null}
      {checks.state === 'failing' ? <CircleX size={11} aria-hidden="true" /> : null}
      {checks.state === 'pending' ? <Clock size={11} aria-hidden="true" /> : null}
      {label}
    </span>
  );
}

function LastCommit({ status }: { status: GitStatus }) {
  const now = useNow();
  const commit = status.lastCommit;
  if (!commit) return null;
  return (
    <div className="rv-last-commit" title={commit.subject}>
      <span className="rv-hash">{shortHash(commit.hash)}</span>
      <span className="rv-last-subject">{commit.subject}</span>
      <span className="rv-last-time">· {relativeTime(commit.ts, now)}</span>
    </div>
  );
}

function ReviewBody({ workspaceId, sessionId }: { workspaceId: Id; sessionId: Id | null }) {
  const git = useGitStatus(workspaceId);
  const { status, rev, reload, apply: applyStatus } = git;
  const { busy, run } = useBusy();
  const workspace = useWorkspace(workspaceId);
  const project = useProject(workspace?.projectId);
  const reviewFile = useUi((s) => s.reviewFile[workspaceId]);
  const notes = useUi((s) => s.reviewNotes[workspaceId]);
  const [scope, setScopeState] = useState<DiffScope>(() => scopeMemory.get(workspaceId) ?? 'working');
  const [filesCollapsed, setFilesCollapsed] = useState(false);
  const isMobile = useIsMobile();

  const lists = useMemo(() => (status ? scopeLists(status) : NO_LISTS), [status]);
  const activeList = lists[scope];
  const activePaths = useMemo(() => activeList.map((change) => change.path), [activeList]);

  const setScope = useCallback(
    (next: DiffScope) => {
      scopeMemory.set(workspaceId, next);
      setScopeState(next);
    },
    [workspaceId],
  );

  // The first status decides where to start, unless the person already chose a scope here.
  const scopeDecided = useRef(scopeMemory.has(workspaceId));
  useEffect(() => {
    if (!status || scopeDecided.current) return;
    scopeDecided.current = true;
    const initial = defaultScope(lists);
    if (initial !== scope) setScopeState(initial);
  }, [status, lists, scope]);

  // Selection. `reviewFile` in the store is the request, the list decides what can be shown.
  const lastIndex = useRef(0);
  const acknowledged = useRef<string | null>(null);
  const selectedPath = pickSelection(activePaths, reviewFile, lastIndex.current);

  useEffect(() => {
    if (!status) return;
    const wanted = reviewFile ?? null;
    if (wanted && wanted !== acknowledged.current && !activePaths.includes(wanted)) {
      // Something outside the panel asked for a file that lives in another scope: go there.
      const other = scopeHolding(lists, wanted, scope);
      if (other) {
        acknowledged.current = wanted;
        setScope(other);
        return;
      }
    }
    acknowledged.current = selectedPath;
    lastIndex.current = selectedPath ? Math.max(0, activePaths.indexOf(selectedPath)) : 0;
    if (selectedPath !== wanted) ui().setReviewFile(workspaceId, selectedPath);
  }, [status, lists, scope, activePaths, reviewFile, selectedPath, setScope, workspaceId]);

  const select = useCallback(
    (nextScope: DiffScope, path: string) => {
      acknowledged.current = path;
      setScope(nextScope);
      ui().setReviewFile(workspaceId, path);
    },
    [setScope, workspaceId],
  );

  const switchScope = useCallback(
    (next: DiffScope) => {
      if (next === scope) return;
      const list = lists[next];
      const keep = selectedPath && list.some((change) => change.path === selectedPath) ? selectedPath : (list[0]?.path ?? null);
      acknowledged.current = keep;
      lastIndex.current = 0;
      setScope(next);
      ui().setReviewFile(workspaceId, keep);
    },
    [scope, lists, selectedPath, setScope, workspaceId],
  );

  // A tap in the list. On a phone the list then folds away, so the diff gets the screen;
  // the bar above it and the previous / next buttons lead to the other files.
  const pick = useCallback(
    (nextScope: DiffScope, path: string) => {
      select(nextScope, path);
      if (isMobile) setFilesCollapsed(true);
    },
    [select, isMobile],
  );

  const nav = useMemo(() => navOrder(lists, scope), [lists, scope]);
  const navIndex = selectedPath ? nav.findIndex((item) => item.scope === scope && item.path === selectedPath) : -1;

  const step = useCallback(
    (delta: number): boolean => {
      const current = selectedPath ? { scope, path: selectedPath } : null;
      const next = stepNav(nav, current, delta);
      if (!next || (current && next.scope === current.scope && next.path === current.path)) return false;
      select(next.scope, next.path);
      return true;
    },
    [nav, scope, selectedPath, select],
  );

  const act = useCallback(
    async (key: string, action: () => Promise<GitStatus>) => {
      const next = await run(key, action);
      if (next) applyStatus(next);
      return next;
    },
    [run, applyStatus],
  );

  const stage = useCallback(
    (change: FileChange) => void act(`file:${change.path}`, () => api.git.stage(workspaceId, [change.path])),
    [act, workspaceId],
  );
  const unstage = useCallback(
    (change: FileChange) => void act(`file:${change.path}`, () => api.git.unstage(workspaceId, pathsOf([change], true))),
    [act, workspaceId],
  );
  const discard = useCallback(
    (change: FileChange) => void act(`file:${change.path}`, () => api.git.discard(workspaceId, [change.path])),
    [act, workspaceId],
  );
  const stageAll = useCallback(
    () => void act('stage-all', () => api.git.stage(workspaceId, pathsOf(lists.working))),
    [act, lists, workspaceId],
  );
  const unstageAll = useCallback(
    () => void act('unstage-all', () => api.git.unstage(workspaceId, pathsOf(lists.staged, true))),
    [act, lists, workspaceId],
  );
  const openFile = useCallback(
    (path: string) => {
      ui().setOpenFile(workspaceId, path);
      ui().openRight('files');
    },
    [workspaceId],
  );
  const jumpToNote = useCallback((path: string) => ui().setReviewFile(workspaceId, path), [workspaceId]);

  const diff = useFileDiff(workspaceId, scope, selectedPath, rev);
  const selectedChange = useMemo(
    () => activeList.find((change) => change.path === selectedPath) ?? null,
    [activeList, selectedPath],
  );

  if (!status) {
    // A folder without git answers with an error or with nothing useful. Say what it is rather than "failed".
    if (git.error && project && !project.isGitRepo) return <NotARepo />;
    if (git.error) {
      return (
        <div className="rv-fill rv-state" role="alert">
          <TriangleAlert size={18} aria-hidden="true" />
          <span className="rv-error-text">{git.error}</span>
          <button type="button" className="btn sec sm" disabled={git.loading} onClick={reload}>
            {git.loading ? <span className="spinner" aria-hidden="true" /> : null}
            Retry
          </button>
        </div>
      );
    }
    return (
      <div className="rv-fill rv-state">
        <span className="spinner" aria-hidden="true" />
        Loading changes...
      </div>
    );
  }
  if (!status.branch && project && !project.isGitRepo) return <NotARepo />;

  const nothing = scope === 'branch' ? lists.branch.length === 0 : status.changes.length === 0;
  const fileCount = scope === 'branch' ? lists.branch.length : status.changes.length;
  const selectedName = selectedPath ? splitPath(selectedPath).name : null;
  const noteCount = selectedPath ? countNotes(notes, selectedPath) : 0;

  return (
    <>
      <div className="rv-head">
        <span className="rv-branch" title={status.branch ?? 'No branch is checked out'}>
          <GitBranch size={14} aria-hidden="true" />
          <span className="truncate">{status.branch ?? 'Detached HEAD'}</span>
        </span>
        {status.upstream ? (
          <span className="rv-counters" title={`${plural(status.ahead, 'commit')} ahead of ${status.upstream}, ${status.behind} behind`}>
            <span className="rv-counter" data-on={status.ahead > 0 ? 'true' : undefined}>
              <ArrowUp size={11} aria-label="Ahead" />
              {status.ahead}
            </span>
            <span className="rv-counter" data-on={status.behind > 0 ? 'true' : undefined}>
              <ArrowDown size={11} aria-label="Behind" />
              {status.behind}
            </span>
          </span>
        ) : status.branch ? (
          <span className="rv-unpublished" title="This branch has no upstream yet">
            Not published
          </span>
        ) : null}
        <span className="rv-space" />
        {status.pullRequest ? <PullRequestChip pr={status.pullRequest} /> : null}
        {status.pullRequest?.checks ? <ChecksChip checks={status.pullRequest.checks} /> : null}
        <button type="button" className="icon-btn sm" aria-label="Refresh" title="Refresh" disabled={git.loading} onClick={reload}>
          {git.loading ? <span className="spinner" aria-hidden="true" /> : <RefreshCw size={14} aria-hidden="true" />}
        </button>
      </div>

      {git.error ? (
        <div className="rv-error-bar" role="alert">
          <span className="rv-error-text">{git.error}</span>
          <button type="button" className="btn ghost sm" onClick={reload}>
            Retry
          </button>
        </div>
      ) : null}

      <div className="rv-scope">
        <div className="segmented" role="group" aria-label="Diff scope">
          {(['working', 'staged', 'branch'] as const).map((id) => (
            <button
              key={id}
              type="button"
              className={scope === id ? 'active' : undefined}
              aria-pressed={scope === id}
              title={SCOPE_HINT[id]}
              onClick={() => switchScope(id)}
            >
              <span>{id === 'working' ? 'Working' : id === 'staged' ? 'Staged' : 'Branch'}</span>
              {id === 'branch' && status.baseBranch ? <span className="rv-seg-base">vs {status.baseBranch}</span> : null}
              {lists[id].length ? <span className="rv-seg-count">{lists[id].length}</span> : null}
            </button>
          ))}
        </div>
      </div>

      <div className="rv-body">
        {nothing ? (
          <div className="rv-fill empty-state">
            <CircleCheck aria-hidden="true" />
            <div className="rv-empty-title">{scope === 'branch' ? 'No changes on this branch' : 'Working tree clean'}</div>
            {scope === 'branch' && status.baseBranch ? (
              <div>Nothing differs from {status.baseBranch}</div>
            ) : null}
            <LastCommit status={status} />
            {scope !== 'branch' && lists.branch.length ? (
              <button type="button" className="btn sec sm" onClick={() => switchScope('branch')}>
                View branch changes ({lists.branch.length})
              </button>
            ) : null}
            {scope === 'branch' && status.changes.length ? (
              <button type="button" className="btn sec sm" onClick={() => switchScope(lists.working.length ? 'working' : 'staged')}>
                View uncommitted changes ({status.changes.length})
              </button>
            ) : null}
          </div>
        ) : (
          <>
            <div className="rv-files" data-collapsed={filesCollapsed ? 'true' : undefined}>
              <button
                type="button"
                className="rv-files-bar"
                aria-expanded={!filesCollapsed}
                onClick={() => setFilesCollapsed((value) => !value)}
              >
                {filesCollapsed ? <ChevronRight size={13} aria-hidden="true" /> : <ChevronDown size={13} aria-hidden="true" />}
                <span className="rv-section-label">Files</span>
                <span className="count">{fileCount}</span>
                {filesCollapsed && selectedName ? <span className="rv-files-current">{selectedName}</span> : null}
              </button>
              <FileList
                scope={scope}
                lists={lists}
                selectedPath={selectedPath}
                busy={busy}
                onSelect={pick}
                onStep={step}
                onStage={stage}
                onUnstage={unstage}
                onDiscard={discard}
                onOpen={openFile}
                onStageAll={stageAll}
                onUnstageAll={unstageAll}
              />
            </div>
            <div className="rv-pane">
              {selectedChange ? (
                <DiffView
                  workspaceId={workspaceId}
                  scope={scope}
                  change={selectedChange}
                  state={diff}
                  noteCount={noteCount}
                  hasPrevious={navIndex > 0}
                  hasNext={navIndex !== -1 && navIndex < nav.length - 1}
                  onStep={step}
                  onOpenFile={openFile}
                />
              ) : (
                <div className="rv-fill empty-state">
                  <div className="rv-empty-title">{scope === 'staged' ? 'Nothing staged' : 'No unstaged changes'}</div>
                  {scope === 'staged' && lists.working.length ? (
                    <button type="button" className="btn sec sm" onClick={() => switchScope('working')}>
                      View working changes ({lists.working.length})
                    </button>
                  ) : null}
                  {scope === 'working' && lists.staged.length ? (
                    <button type="button" className="btn sec sm" onClick={() => switchScope('staged')}>
                      View staged changes ({lists.staged.length})
                    </button>
                  ) : null}
                </div>
              )}
            </div>
          </>
        )}
      </div>

      <div className="rv-foot">
        <AutoReview sessionId={sessionId} workspaceId={workspaceId} onJump={jumpToNote} />
        <NotesTray workspaceId={workspaceId} sessionId={sessionId} notes={notes ?? NO_NOTES} onJump={jumpToNote} />
        <CommitBox workspaceId={workspaceId} status={status} busy={busy} act={act} run={run} />
        <FinishBox workspaceId={workspaceId} status={status} busy={busy} act={act} />
        <RecentCommits workspaceId={workspaceId} rev={rev} />
      </div>
    </>
  );
}

function NotARepo() {
  return (
    <div className="rv-fill empty-state">
      <FolderX aria-hidden="true" />
      <div className="rv-empty-title">Not a git repository</div>
      <div>Changes can be reviewed once this folder is under git</div>
    </div>
  );
}

/**
 * Review of what an agent changed in its worktree: files, diff, notes back to
 * the agent, then commit, push and pull request. Fills its parent and lays
 * itself out by its own width.
 */
export function ReviewPanel(props: { workspaceId: Id; sessionId: Id | null }) {
  return (
    <div className="rv-root">
      {/* Everything inside belongs to one workspace. A fresh mount per workspace keeps two of them from mixing. */}
      <ReviewBody key={props.workspaceId} workspaceId={props.workspaceId} sessionId={props.sessionId} />
    </div>
  );
}
