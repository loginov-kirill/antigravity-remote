import { memo, useEffect, useMemo, useRef, useState } from 'react';
import { Check, Copy, GitBranch, Plus, Trash2, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME, type Id, type Project, type Workspace } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { guard, updateProject } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { effortLabel, modelLabel, permissionModeLabel, useModels } from '../../lib/models.ts';
import { useData, useProject } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { attempt } from './attempt.ts';
import { useCopy } from './clipboard.ts';
import { draftFromProject, projectPatch, type ProjectDraft } from './logic/project.ts';
import { Field, Note, SectionLabel } from './parts.tsx';
import { PromptTemplates } from './PromptTemplates.tsx';
import { SetupLog, SetupPill } from './SetupState.tsx';

export function ProjectSettingsDialog({ projectId }: { projectId: Id }) {
  const project = useProject(projectId);
  const close = () => ui().closeDialog();
  if (!project) {
    return (
      <Dialog className="dlg-dialog" title="Project settings" onClose={close}>
        <div className="empty-state">This project is no longer in {PRODUCT_NAME}.</div>
      </Dialog>
    );
  }
  return <ProjectSettings project={project} onClose={close} />;
}

function ProjectSettings({ project, onClose }: { project: Project; onClose(): void }) {
  const [draft, setDraft] = useState<ProjectDraft>(() => draftFromProject(project));
  const [problem, setProblem] = useState<{ field: keyof ProjectDraft; error: string } | null>(null);
  const [saving, setSaving] = useState(false);
  const [saved, setSaved] = useState(false);
  const savedTimer = useRef<number | null>(null);
  const { copied, copy } = useCopy();

  useEffect(
    () => () => {
      if (savedTimer.current) window.clearTimeout(savedTimer.current);
    },
    [],
  );

  const pending = projectPatch(project, draft);
  const dirty = !pending.ok || pending.patch !== null;

  const edit = (patch: Partial<ProjectDraft>) => {
    setDraft((current) => ({ ...current, ...patch }));
    setProblem(null);
    setSaved(false);
  };

  const save = async () => {
    if (saving) return;
    const result = projectPatch(project, draft);
    if (!result.ok) {
      setProblem({ field: result.field, error: result.error });
      return;
    }
    setProblem(null);
    if (!result.patch) return;
    setSaving(true);
    const updated = await guard(api.projects.update(project.id, result.patch), 'Project not saved');
    setSaving(false);
    if (!updated) return;
    useData.setState((s) => ({ projects: { ...s.projects, [updated.id]: updated } }));
    // Show what the daemon stored: it trims the script and normalizes the paths.
    setDraft(draftFromProject(updated));
    setSaved(true);
    if (savedTimer.current) window.clearTimeout(savedTimer.current);
    savedTimer.current = window.setTimeout(() => setSaved(false), 2200);
  };

  return (
    <Dialog
      className="dlg-dialog"
      title={`Project settings · ${project.name}`}
      width={600}
      onClose={onClose}
      footer={
        <>
          <span className="dlg-foot-status" role="status">
            {saved ? (
              <>
                <Check size={13} aria-hidden="true" /> Saved
              </>
            ) : dirty ? (
              'Unsaved changes'
            ) : null}
          </span>
          <button type="button" className="btn ghost" onClick={onClose}>
            Close
          </button>
          <button type="button" className="btn" disabled={!dirty || saving} onClick={() => void save()}>
            {saving ? <span className="spinner" aria-hidden="true" /> : null}
            {saving ? 'Saving...' : 'Save'}
          </button>
        </>
      }
    >
      {/* Focus starts here, not in the name field: a stray key must not rename the
          project, and a phone should not open its keyboard over the settings. */}
      <span className="dlg-focus-anchor" data-autofocus tabIndex={-1} />
      <Field label="Name" error={problem?.field === 'name' ? problem.error : null}>
        <input
          className="input"
          value={draft.name}
          onChange={(event) => edit({ name: event.target.value })}
          maxLength={120}
          autoComplete="off"
          disabled={saving}
        />
      </Field>

      <Field label="Path" as="group" hint={project.isGitRepo ? undefined : 'A plain folder, not a git repository.'}>
        <div className="dlg-path">
          <code className="mono dlg-path-text">{project.path}</code>
          <button
            type="button"
            className="icon-btn sm"
            aria-label={copied ? 'Path copied' : 'Copy path'}
            title={copied ? 'Copied' : 'Copy path'}
            onClick={() => void copy(project.path)}
          >
            {copied ? <Check size={13} /> : <Copy size={13} />}
          </button>
        </div>
      </Field>

      <SectionLabel>After every turn</SectionLabel>
      <Field
        label="Check command"
        hint="Runs in the session's workspace each time a turn finishes, for example npm test. The session shows a green or red dot with the output. Empty turns it off."
        error={problem?.field === 'checkCommand' ? problem.error : null}
      >
        <input
          className="input mono"
          value={draft.checkCommand}
          onChange={(event) => edit({ checkCommand: event.target.value })}
          placeholder="npm run typecheck && npm test"
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          disabled={saving}
        />
      </Field>

      <label className="dlg-check dlg-review-check">
        <input
          type="checkbox"
          checked={project.reviewAfterTurn === true}
          onChange={(event) => void updateProject(project.id, { reviewAfterTurn: event.target.checked })}
        />
        <span>
          Review the diff after every turn
          <span className="field-hint">
            A throwaway Claude Code prompt reads the change and leaves line notes in the review panel. It costs a small
            request per turn.
          </span>
        </span>
      </label>

      <SectionLabel>New worktrees</SectionLabel>
      {!project.isGitRepo ? (
        <Note tone="info">Worktrees need a git repository. These two settings apply once this folder is one.</Note>
      ) : null}
      <Field
        label="Setup script"
        hint="Runs once in every new worktree, for example npm install."
        error={problem?.field === 'setupScript' ? problem.error : null}
      >
        <textarea
          className="textarea mono dlg-code-area"
          rows={3}
          value={draft.setupScript}
          onChange={(event) => edit({ setupScript: event.target.value })}
          placeholder="npm install"
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          disabled={saving}
        />
      </Field>
      <Field
        label="Copy into new worktrees"
        hint="One relative path per line, for example .env. Copied from the main checkout."
        error={problem?.field === 'copyOnCreate' ? problem.error : null}
      >
        <textarea
          className="textarea mono dlg-code-area"
          rows={3}
          value={draft.copyOnCreate}
          onChange={(event) => edit({ copyOnCreate: event.target.value })}
          placeholder=".env"
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          disabled={saving}
        />
      </Field>

      <PromptTemplates project={project} />
      <RememberedDefaults project={project} />
      <Worktrees project={project} />
      <DangerZone project={project} onRemoved={onClose} />
    </Dialog>
  );
}

// ---------------------------------------------------------------------------
// Remembered defaults
// ---------------------------------------------------------------------------

function RememberedDefaults({ project }: { project: Project }) {
  const models = useModels();
  const rows: { key: string; label: string; value: string | null; clear(): void }[] = [
    {
      key: 'model',
      label: 'Model',
      value: project.defaultModel ? modelLabel(project.defaultModel, models) : null,
      clear: () => void updateProject(project.id, { defaultModel: null }),
    },
    {
      key: 'effort',
      label: 'Effort',
      value: project.defaultEffort ? effortLabel(project.defaultEffort) : null,
      clear: () => void updateProject(project.id, { defaultEffort: null }),
    },
    {
      key: 'mode',
      label: 'Permission mode',
      value: project.defaultPermissionMode ? permissionModeLabel(project.defaultPermissionMode) : null,
      clear: () => void updateProject(project.id, { defaultPermissionMode: null }),
    },
  ];
  return (
    <>
      <SectionLabel>Remembered defaults</SectionLabel>
      <div className="dlg-card-list">
        {rows.map((row) => (
          <div key={row.key} className="dlg-default-row">
            <span className="dlg-default-label">{row.label}</span>
            <span className={`dlg-default-value truncate${row.value ? '' : ' dlg-muted'}`}>{row.value ?? 'Not set'}</span>
            <button
              type="button"
              className="btn ghost sm"
              disabled={!row.value}
              aria-label={`Clear remembered ${row.label.toLowerCase()}`}
              onClick={row.clear}
            >
              Clear
            </button>
          </div>
        ))}
      </div>
      <span className="field-hint dlg-after-list">
        The last model, effort and mode chosen in a session of this project. New sessions here start with them. Cleared
        ones fall back to the defaults in Settings.
      </span>
    </>
  );
}

// ---------------------------------------------------------------------------
// Worktrees
// ---------------------------------------------------------------------------

function Worktrees({ project }: { project: Project }) {
  const workspacesMap = useData((s) => s.workspaces);
  const sessionsMap = useData((s) => s.sessions);

  const worktrees = useMemo(
    () =>
      Object.values(workspacesMap)
        .filter((w) => w.projectId === project.id && w.kind === 'worktree')
        .sort((a, b) => b.createdAt - a.createdAt),
    [workspacesMap, project.id],
  );
  const sessionCounts = useMemo(() => {
    const counts: Record<Id, number> = {};
    for (const session of Object.values(sessionsMap)) {
      if (session.projectId === project.id) counts[session.workspaceId] = (counts[session.workspaceId] ?? 0) + 1;
    }
    return counts;
  }, [sessionsMap, project.id]);

  return (
    <>
      <div className="dlg-section-head">
        <SectionLabel>Worktrees{worktrees.length ? ` (${worktrees.length})` : ''}</SectionLabel>
        {project.isGitRepo ? (
          <button
            type="button"
            className="btn ghost sm"
            onClick={() => ui().openDialog({ kind: 'new-workspace', projectId: project.id })}
          >
            <Plus size={12} aria-hidden="true" />
            New worktree
          </button>
        ) : null}
      </div>
      {worktrees.length === 0 ? (
        <div className="dlg-empty-line">
          {project.isGitRepo ? 'No worktrees yet. Sessions run in the main checkout.' : 'Not a git repository.'}
        </div>
      ) : (
        <ul className="dlg-card-list">
          {worktrees.map((workspace) => (
            <WorktreeRow key={workspace.id} workspace={workspace} sessionCount={sessionCounts[workspace.id] ?? 0} />
          ))}
        </ul>
      )}
    </>
  );
}

type RemoveStep = 'idle' | 'confirm' | 'dirty';

const WorktreeRow = memo(function WorktreeRow({ workspace, sessionCount }: { workspace: Workspace; sessionCount: number }) {
  const [step, setStep] = useState<RemoveStep>('idle');
  const [deleteBranch, setDeleteBranch] = useState(false);
  const [busy, setBusy] = useState(false);
  const [logOpen, setLogOpen] = useState(false);
  const missing = workspace.archivedAt !== null;
  const log = workspace.setup.log;

  const remove = async (force: boolean) => {
    if (busy) return;
    setBusy(true);
    const result = await attempt(
      api.workspaces.remove(workspace.id, { deleteBranch: deleteBranch || undefined, force: force || undefined }),
      ['worktree_dirty'],
      'Could not remove the worktree',
    );
    if (result.ok) {
      // The row goes away with the workspace; no state to reset.
      useData.setState((s) => {
        if (!s.workspaces[workspace.id]) return s;
        const workspaces = { ...s.workspaces };
        delete workspaces[workspace.id];
        return { workspaces };
      });
      return;
    }
    setBusy(false);
    if (result.code === 'worktree_dirty') setStep('dirty');
  };

  const cancel = () => {
    setStep('idle');
    setDeleteBranch(false);
  };

  return (
    <li className="dlg-wt">
      <div className="dlg-wt-main">
        <GitBranch size={14} className="dlg-wt-icon" aria-hidden="true" />
        <div className="dlg-wt-text">
          <div className="dlg-wt-name truncate">{workspace.name}</div>
          <div className="dlg-wt-branch mono truncate">
            {workspace.branch ?? 'No branch'}
            {workspace.baseBranch ? <span className="dlg-muted"> from {workspace.baseBranch}</span> : null}
          </div>
        </div>
        <div className="dlg-wt-side">
          {missing ? (
            <span className="tint-pill dlg-setup-pill" data-setup="failed">
              Folder missing
            </span>
          ) : (
            <SetupPill state={workspace.setup.state} />
          )}
          {log ? (
            <button type="button" className="btn ghost sm" aria-expanded={logOpen} onClick={() => setLogOpen((v) => !v)}>
              {logOpen ? 'Hide log' : 'Log'}
            </button>
          ) : null}
          <button
            type="button"
            className="icon-btn sm dlg-wt-remove"
            aria-label={`Remove worktree ${workspace.name}`}
            title="Remove worktree"
            disabled={step !== 'idle'}
            onClick={() => setStep('confirm')}
          >
            <Trash2 size={14} />
          </button>
        </div>
      </div>

      {logOpen && log ? <SetupLog log={log} /> : null}

      {step === 'confirm' ? (
        <div className="dlg-confirm">
          <div className="dlg-confirm-text">
            Remove this worktree?{' '}
            {sessionCount > 0
              ? `Its ${sessionCount === 1 ? 'session is' : `${sessionCount} sessions are`} removed with it. `
              : ''}
            {missing ? 'Its folder is already gone, so only the record is cleaned up.' : 'The folder is deleted from disk.'}
          </div>
          {workspace.branch ? (
            <label className="dlg-check">
              <input
                type="checkbox"
                checked={deleteBranch}
                disabled={busy}
                onChange={(event) => setDeleteBranch(event.target.checked)}
              />
              <span>
                Also delete the branch <span className="mono">{workspace.branch}</span>
              </span>
            </label>
          ) : null}
          <div className="dlg-confirm-actions">
            <button type="button" className="btn ghost sm" disabled={busy} onClick={cancel}>
              Cancel
            </button>
            <button type="button" className="btn danger sm" disabled={busy} onClick={() => void remove(false)}>
              {busy ? <span className="spinner" aria-hidden="true" /> : null}
              Remove
            </button>
          </div>
        </div>
      ) : null}

      {step === 'dirty' ? (
        <div className="dlg-confirm" data-tone="danger" role="alert">
          <div className="dlg-confirm-text">
            <TriangleAlert size={13} aria-hidden="true" /> This worktree has uncommitted changes. Removing it anyway
            discards them{deleteBranch ? ' and deletes the branch even if it is not merged' : ''}. This cannot be undone.
          </div>
          <div className="dlg-confirm-actions">
            <button type="button" className="btn ghost sm" disabled={busy} onClick={cancel}>
              Keep it
            </button>
            <button type="button" className="btn danger sm" disabled={busy} onClick={() => void remove(true)}>
              {busy ? <span className="spinner" aria-hidden="true" /> : null}
              Discard changes and remove
            </button>
          </div>
        </div>
      ) : null}
    </li>
  );
});

// ---------------------------------------------------------------------------
// Danger zone
// ---------------------------------------------------------------------------

function DangerZone({ project, onRemoved }: { project: Project; onRemoved(): void }) {
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);

  const remove = async () => {
    if (busy) return;
    setBusy(true);
    const result = await guard(api.projects.remove(project.id), 'Could not remove the project');
    if (!result) {
      setBusy(false);
      return;
    }
    onRemoved();
  };

  return (
    <>
      <SectionLabel>Danger zone</SectionLabel>
      <div className="dlg-danger">
        <div className="dlg-danger-text">
          <div className="dlg-danger-title">Remove project from {PRODUCT_NAME}</div>
          <div className="dlg-danger-hint">
            {PRODUCT_NAME} forgets this project and its sessions. Nothing is deleted from disk: the folder, its branches and its
            worktrees stay where they are.
          </div>
        </div>
        {confirming ? (
          <div className="dlg-confirm-actions">
            <button type="button" className="btn ghost sm" disabled={busy} onClick={() => setConfirming(false)}>
              Cancel
            </button>
            <button type="button" className="btn danger sm" disabled={busy} onClick={() => void remove()}>
              {busy ? <span className="spinner" aria-hidden="true" /> : null}
              Remove {project.name}
            </button>
          </div>
        ) : (
          <button type="button" className="btn danger sm" onClick={() => setConfirming(true)}>
            Remove project...
          </button>
        )}
      </div>
    </>
  );
}
