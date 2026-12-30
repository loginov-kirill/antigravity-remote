import { useEffect, useMemo, useRef, useState } from 'react';
import { File as FileIcon, Folder, FolderGit2, FolderPlus, GitBranch, Paperclip, Play, X } from 'lucide-react';
import type { Effort, Id, SessionEngine } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { ModelPicker } from '../../components/ModelPicker.tsx';
import { PermissionPicker } from '../../components/PermissionPicker.tsx';
import { launchAntigravity } from '../antigravity/actions.ts';
import { attachFiles, EMPTY_ATTACHMENTS, NEW_SESSION_DRAFT, usePendingAttachments } from '../chat/attachments.ts';
import { createSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { shortPath } from '../../lib/format.ts';
import { hotkeyLabel, useAsync } from '../../lib/hooks.ts';
import { isUserProject } from '../../lib/sessions.ts';
import { data, useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import {
  branchChoices,
  buildCreateSessionBody,
  defaultRunTarget,
  pickInitialProject,
  resolveRunTarget,
  sessionOptionDefaults,
  sortProjects,
  splitWorkspaces,
  type RunTarget,
  type SessionOptions,
} from './logic/newSession.ts';
import { Field, Segmented, SelectField, type SegmentedOption } from './parts.tsx';

export interface NewSessionDialogProps {
  projectId?: Id;
  workspaceId?: Id;
  engine?: SessionEngine;
}

export function NewSessionDialog({
  projectId: requestedProjectId,
  workspaceId: requestedWorkspaceId,
  engine: requestedEngine,
}: NewSessionDialogProps) {
  const projectsMap = useData((s) => s.projects);
  const workspacesMap = useData((s) => s.workspaces);
  const settings = useData((s) => s.settings);
  const antigravity = useData((s) => s.host?.antigravity ?? null);
  const projects = useMemo(() => sortProjects(Object.values(projectsMap).filter(isUserProject)), [projectsMap]);
  // Default to explicit dialog request, active filter, open session engine, or last user choice.
  const [engine, setEngineState] = useState<SessionEngine>(() => {
    if (requestedEngine) return requestedEngine;
    const u = ui();
    if (u.engineFilter !== 'all') return u.engineFilter;
    const active = u.selectedSessionId ? data().sessions[u.selectedSessionId] : undefined;
    return active?.engine ?? u.preferredEngine ?? 'claude';
  });
  const setEngine = (next: SessionEngine) => {
    setEngineState(next);
    ui().setPreferredEngine(next);
  };
  const foreign = engine === 'antigravity' && Boolean(antigravity?.found);

  const [chosenProjectId, setChosenProjectId] = useState<Id | null>(() =>
    pickInitialProject({
      requestedProjectId,
      requestedWorkspaceId,
      selectedSessionId: ui().selectedSessionId,
      projects: data().projects,
      workspaces: data().workspaces,
      sessions: data().sessions,
    }),
  );
  // The chosen project can be removed on another device while the dialog is open.
  const project = (chosenProjectId ? projectsMap[chosenProjectId] : undefined) ?? projects[0];
  const { main, worktrees } = useMemo(() => splitWorkspaces(workspacesMap, project?.id), [workspacesMap, project?.id]);

  const [target, setTarget] = useState<RunTarget>(() => {
    const state = data();
    const requested = requestedWorkspaceId ? state.workspaces[requestedWorkspaceId] : null;
    const initial = chosenProjectId ? state.projects[chosenProjectId] : undefined;
    return defaultRunTarget(initial, state.settings, requested?.projectId === initial?.id ? requested : null);
  });
  const [existingId, setExistingId] = useState<Id | null>(requestedWorkspaceId ?? null);
  const [worktreeName, setWorktreeName] = useState('');
  const [baseBranch, setBaseBranch] = useState<string | null>(null);
  const [prompt, setPrompt] = useState('');
  const [options, setOptions] = useState<SessionOptions>(() =>
    sessionOptionDefaults(chosenProjectId ? data().projects[chosenProjectId] : undefined, data().settings),
  );
  // Once someone picked a model or mode here, switching the project must not undo it.
  const optionsTouched = useRef(false);
  const agOptionsTouched = useRef(false);
  const [agOptions, setAgOptions] = useState<{ model: string | null; effort: Effort | null }>(() => {
    const initial = chosenProjectId ? data().projects[chosenProjectId] : undefined;
    return {
      model: initial?.defaultAntigravityModel ?? null,
      effort: initial?.defaultAntigravityEffort ?? null,
    };
  });
  const [busy, setBusy] = useState(false);
  const attachments = usePendingAttachments((s) => s.bySession[NEW_SESSION_DRAFT] ?? EMPTY_ATTACHMENTS);
  const fileInput = useRef<HTMLInputElement>(null);

  // Files picked here belong to this dialog: closing it without starting drops them.
  useEffect(() => () => usePendingAttachments.getState().clear(NEW_SESSION_DRAFT), []);

  // A screenshot is pasted at the dialog, not at one field, so the whole dialog takes it.
  useEffect(() => {
    const onPaste = (event: ClipboardEvent) => {
      const files = Array.from(event.clipboardData?.files ?? []);
      if (!files.length) return;
      event.preventDefault();
      void attachFiles(NEW_SESSION_DRAFT, files);
    };
    document.addEventListener('paste', onPaste);
    return () => document.removeEventListener('paste', onPaste);
  }, []);

  const isGitRepo = project?.isGitRepo ?? false;
  const activeTarget = resolveRunTarget(target, isGitRepo, worktrees.length);
  const activeExistingId =
    existingId && worktrees.some((w) => w.id === existingId) ? existingId : (worktrees[0]?.id ?? null);

  const wantsBranches = activeTarget === 'new' && isGitRepo;
  const branches = useAsync(
    () => (wantsBranches && project ? api.projects.branches(project.id) : Promise.resolve(null)),
    [project?.id, wantsBranches],
  );
  const branchOptions = useMemo(
    () =>
      branchChoices(branches.data?.branches ?? [], [project?.defaultBranch, branches.data?.current]).map((name) => ({
        value: name,
        label: name,
        detail: name === project?.defaultBranch ? 'default' : undefined,
      })),
    [branches.data, project?.defaultBranch],
  );
  const activeBase = baseBranch ?? project?.defaultBranch ?? branches.data?.current ?? null;

  const chooseProject = (id: Id) => {
    const next = projectsMap[id];
    setChosenProjectId(id);
    setTarget(defaultRunTarget(next, settings));
    setExistingId(null);
    setBaseBranch(null);
    if (!optionsTouched.current) setOptions(sessionOptionDefaults(next, settings));
    if (!agOptionsTouched.current) {
      setAgOptions({
        model: next?.defaultAntigravityModel ?? null,
        effort: next?.defaultAntigravityEffort ?? null,
      });
    }
  };

  const start = async () => {
    if (!project || busy) return;
    setBusy(true);
    const session = await createSession(
      buildCreateSessionBody({
        engine: foreign ? 'antigravity' : 'claude',
        projectId: project.id,
        target: activeTarget,
        mainWorkspaceId: main?.id ?? null,
        existingWorkspaceId: activeExistingId,
        worktreeName,
        baseBranch: activeBase,
        prompt,
        attachments,
        ...(foreign ? { ...options, model: agOptions.model, effort: agOptions.effort } : options),
      }),
    );
    if (!session) {
      setBusy(false);
      return;
    }
    usePendingAttachments.getState().clear(NEW_SESSION_DRAFT);
    // Someone may have opened another dialog while the session was starting: leave that one alone.
    if (ui().dialog?.kind === 'new-session') ui().closeDialog();
  };
  const startRef = useRef(start);
  startRef.current = start;

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== 'Enter' || !(event.metaKey || event.ctrlKey)) return;
      event.preventDefault();
      void startRef.current();
    };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, []);

  const targetOptions: SegmentedOption<RunTarget>[] = [
    { value: 'main', label: 'Main checkout' },
    {
      value: 'new',
      label: 'New worktree',
      disabled: !isGitRepo,
      title: isGitRepo ? undefined : 'Worktrees need a git repository',
    },
  ];
  if (worktrees.length > 0) targetOptions.push({ value: 'existing', label: 'Existing worktree' });

  const projectOptions = useMemo(
    () =>
      projects.map((p) => ({
        value: p.id,
        label: p.name,
        detail: shortPath(p.path),
        icon: p.isGitRepo ? <FolderGit2 aria-hidden="true" /> : <Folder aria-hidden="true" />,
      })),
    [projects],
  );

  return (
    <Dialog
      className="dlg-dialog"
      title="New session"
      width={600}
      onClose={() => ui().closeDialog()}
      onDropFiles={(files) => {
        if (!busy) void attachFiles(NEW_SESSION_DRAFT, files);
      }}
      footer={
        <>
          <span className="dlg-foot-hint">
            <span className="kbd">{hotkeyLabel('mod+Enter')}</span> to start
          </span>
          <button type="button" className="btn ghost" onClick={() => ui().closeDialog()}>
            Cancel
          </button>
          <button
            type="button"
            className="btn"
            disabled={!project || busy || (foreign && !prompt.trim() && !attachments.length)}
            onClick={() => void start()}
          >
            {busy ? <span className="spinner" aria-hidden="true" /> : null}
            {busy ? 'Starting...' : 'Start session'}
          </button>
        </>
      }
    >
      <Field label="Project" as="group">
        <SelectField
          value={project?.id ?? null}
          options={projectOptions}
          onChange={chooseProject}
          ariaLabel="Project"
          placeholder="Choose a project"
          disabled={busy}
          action={{
            label: 'Add project...',
            icon: <FolderPlus aria-hidden="true" />,
            onSelect: () => ui().openDialog({ kind: 'add-project' }),
          }}
        />
      </Field>

      {antigravity?.found ? (
        <Field
          label="Agent"
          as="group"
          hint={
            foreign
              ? antigravity.running
                ? 'Runs in the Antigravity app on this Mac, in the folder it has open for the project.'
                : 'Antigravity is not running. Start the app first, then the conversation can begin.'
              : undefined
          }
        >
          <Segmented<SessionEngine>
            value={foreign ? 'antigravity' : 'claude'}
            options={[
              { value: 'claude', label: 'Claude Code' },
              { value: 'antigravity', label: 'Antigravity' },
            ]}
            onChange={setEngine}
            ariaLabel="Agent"
          />
          {foreign && !antigravity.running ? (
            <div style={{ marginTop: 8 }}>
              <button type="button" className="btn sm sec" onClick={() => void launchAntigravity()}>
                <Play size={12} aria-hidden="true" />
                Launch Antigravity
              </button>
            </div>
          ) : null}
        </Field>
      ) : null}

      {foreign ? null : (
      <Field
        label="Where to run"
        as="group"
        hint={
          !isGitRepo
            ? 'Not a git repository, so sessions run in the project folder. Worktrees need git.'
            : activeTarget === 'main'
              ? main?.branch
                ? `Works directly in the project folder, on ${main.branch}.`
                : 'Works directly in the project folder.'
              : undefined
        }
      >
        <Segmented<RunTarget>
          value={activeTarget}
          options={targetOptions}
          onChange={setTarget}
          ariaLabel="Where to run"
          stackOnPhone
        />
        {activeTarget === 'new' ? (
          <div className="dlg-sub dlg-two">
            <Field label="Name" optional>
              <input
                className="input"
                value={worktreeName}
                onChange={(event) => setWorktreeName(event.target.value)}
                placeholder="Generated when empty"
                maxLength={120}
                autoComplete="off"
                autoCapitalize="off"
                spellCheck={false}
                disabled={busy}
              />
            </Field>
            <Field label="Base branch" as="group" error={branches.error ? 'Could not load the branches.' : null}>
              <SelectField
                value={activeBase}
                options={branchOptions}
                onChange={setBaseBranch}
                ariaLabel="Base branch"
                placeholder={branches.loading ? 'Loading...' : 'Current branch'}
                loading={branches.loading}
                disabled={busy}
                mono
                emptyText="No branches found"
              />
            </Field>
          </div>
        ) : null}
        {activeTarget === 'existing' ? (
          <div className="dlg-sub dlg-pick-list" role="radiogroup" aria-label="Worktree">
            {worktrees.map((workspace) => (
              <button
                key={workspace.id}
                type="button"
                role="radio"
                aria-checked={workspace.id === activeExistingId}
                className={`dlg-pick${workspace.id === activeExistingId ? ' active' : ''}`}
                disabled={busy}
                onClick={() => setExistingId(workspace.id)}
              >
                <GitBranch size={14} aria-hidden="true" />
                <span className="dlg-pick-name truncate">{workspace.name}</span>
                <span className="dlg-pick-detail mono truncate">{workspace.branch ?? 'No branch'}</span>
              </button>
            ))}
          </div>
        ) : null}
      </Field>
      )}

      <Field label="Prompt" as="group" hint={foreign ? 'Antigravity starts a conversation from its first message.' : undefined}>
        <textarea
          className="textarea dlg-prompt"
          data-autofocus
          rows={6}
          value={prompt}
          aria-label="Prompt"
          onChange={(event) => setPrompt(event.target.value)}
          placeholder={foreign ? 'What should Antigravity do?' : 'What should Claude do?'}
          disabled={busy}
        />
        <div className="dlg-attachments">
          <button
            type="button"
            className="dlg-attach-add"
            disabled={busy}
            onClick={() => fileInput.current?.click()}
          >
            <Paperclip size={13} aria-hidden="true" />
            Attach
          </button>
          {attachments.map((attachment) => (
            <span key={attachment.id} className="dlg-attach" title={attachment.name}>
              {attachment.kind === 'image' && attachment.data ? (
                <img
                  className="dlg-attach-thumb"
                  src={`data:${attachment.mediaType};base64,${attachment.data}`}
                  alt=""
                />
              ) : (
                <FileIcon size={13} aria-hidden="true" />
              )}
              <span className="truncate">{attachment.name}</span>
              <button
                type="button"
                className="dlg-attach-x"
                aria-label={`Remove ${attachment.name}`}
                disabled={busy}
                onClick={() => usePendingAttachments.getState().remove(NEW_SESSION_DRAFT, attachment.id)}
              >
                <X size={12} />
              </button>
            </span>
          ))}
          <input
            ref={fileInput}
            type="file"
            multiple
            hidden
            tabIndex={-1}
            onChange={(event) => {
              const files = Array.from(event.target.files ?? []);
              // Reset, so picking the same file twice in a row still fires.
              event.target.value = '';
              if (files.length) void attachFiles(NEW_SESSION_DRAFT, files);
            }}
          />
        </div>
      </Field>

      <div className="dlg-two">
        <Field label="Model and effort" as="group">
          <ModelPicker
            key={foreign ? 'antigravity' : 'claude'}
            variant="field"
            engine={foreign ? 'antigravity' : 'claude'}
            model={foreign ? agOptions.model : options.model}
            effort={foreign ? agOptions.effort : options.effort}
            disabled={busy}
            onChange={(next) => {
              if (foreign) {
                agOptionsTouched.current = true;
                setAgOptions(next);
                return;
              }
              optionsTouched.current = true;
              setOptions((current) => ({ ...current, ...next }));
            }}
          />
        </Field>
        {foreign ? null : (
        <Field label="Permissions" as="group">
          <PermissionPicker
            variant="field"
            mode={options.permissionMode}
            disabled={busy}
            onChange={(permissionMode) => {
              optionsTouched.current = true;
              setOptions((current) => ({ ...current, permissionMode }));
            }}
          />
        </Field>
        )}
      </div>
    </Dialog>
  );
}
