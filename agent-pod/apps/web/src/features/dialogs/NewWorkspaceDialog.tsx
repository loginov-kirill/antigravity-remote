import { useMemo, useState } from 'react';
import { Check, GitBranch, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME, type CreateWorkspaceBody, type Id, type Workspace } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useAsync } from '../../lib/hooks.ts';
import { useData, useProject, useWorkspace } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { branchChoices } from './logic/newSession.ts';
import { Field, Note, Segmented, SelectField } from './parts.tsx';
import { SetupState } from './SetupState.tsx';

type Mode = 'new' | 'existing';

export function NewWorkspaceDialog({ projectId }: { projectId: Id }) {
  const project = useProject(projectId);
  const worktreeRoot = useData((s) => s.settings.worktreeRoot);
  const branchPrefix = useData((s) => s.settings.branchPrefix);
  const workspacesMap = useData((s) => s.workspaces);

  const [name, setName] = useState('');
  const [mode, setMode] = useState<Mode>('new');
  const [baseBranch, setBaseBranch] = useState<string | null>(null);
  const [existingBranch, setExistingBranch] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [createdId, setCreatedId] = useState<Id | null>(null);
  const [createdFallback, setCreatedFallback] = useState<Workspace | null>(null);
  // The store copy follows the setup script live; the response covers the moment before the event lands.
  const created = useWorkspace(createdId) ?? createdFallback;

  const isGitRepo = project?.isGitRepo ?? false;
  const branches = useAsync(
    () => (isGitRepo ? api.projects.branches(projectId) : Promise.resolve(null)),
    [projectId, isGitRepo],
  );

  const baseOptions = useMemo(
    () =>
      branchChoices(branches.data?.branches ?? [], [project?.defaultBranch, branches.data?.current]).map((branch) => ({
        value: branch,
        label: branch,
        detail: branch === project?.defaultBranch ? 'default' : undefined,
      })),
    [branches.data, project?.defaultBranch],
  );

  // Git refuses to check out a branch that another checkout already holds.
  const existingOptions = useMemo(() => {
    const taken = new Set<string>();
    if (branches.data?.current) taken.add(branches.data.current);
    for (const workspace of Object.values(workspacesMap)) {
      if (workspace.projectId === projectId && workspace.archivedAt === null && workspace.branch) taken.add(workspace.branch);
    }
    return (branches.data?.branches ?? []).filter((branch) => !taken.has(branch)).map((branch) => ({ value: branch, label: branch }));
  }, [branches.data, workspacesMap, projectId]);

  const activeBase = baseBranch ?? project?.defaultBranch ?? branches.data?.current ?? null;
  const activeExisting =
    existingBranch && existingOptions.some((o) => o.value === existingBranch) ? existingBranch : null;
  const canCreate = isGitRepo && !busy && (mode === 'new' || activeExisting !== null);

  const create = async () => {
    if (!canCreate) return;
    const body: CreateWorkspaceBody = {};
    const cleanName = name.trim();
    if (cleanName) body.name = cleanName;
    if (mode === 'existing' && activeExisting) body.existingBranch = activeExisting;
    else if (activeBase) body.baseBranch = activeBase;
    setBusy(true);
    const workspace = await guard(api.projects.createWorkspace(projectId, body), 'Could not create the worktree');
    setBusy(false);
    if (!workspace) return;
    useData.setState((s) => (s.workspaces[workspace.id] ? s : { workspaces: { ...s.workspaces, [workspace.id]: workspace } }));
    setCreatedFallback(workspace);
    setCreatedId(workspace.id);
  };

  const close = () => ui().closeDialog();

  if (!project) {
    return (
      <Dialog className="dlg-dialog" title="New worktree" onClose={close}>
        <div className="empty-state">This project is no longer in {PRODUCT_NAME}.</div>
      </Dialog>
    );
  }

  if (created) {
    return (
      <Dialog
        className="dlg-dialog"
        key="created"
        title="Worktree created"
        onClose={close}
        footer={
          <>
            <button type="button" className="btn ghost" onClick={close}>
              Done
            </button>
            <button
              type="button"
              className="btn"
              data-autofocus
              onClick={() => ui().openDialog({ kind: 'new-session', projectId, workspaceId: created.id })}
            >
              Start a session here
            </button>
          </>
        }
      >
        <div className="dlg-created">
          <span className="dlg-created-mark" aria-hidden="true">
            <Check size={16} />
          </span>
          <div className="dlg-created-text">
            <div className="dlg-created-name">{created.name}</div>
            <div className="dlg-created-meta mono">
              <GitBranch size={12} aria-hidden="true" />
              <span className="truncate">{created.branch ?? 'No branch'}</span>
              {created.baseBranch ? <span className="dlg-muted truncate">from {created.baseBranch}</span> : null}
            </div>
            <div className="dlg-created-path mono">{created.path}</div>
          </div>
        </div>
        <SetupState workspace={created} expanded />
      </Dialog>
    );
  }

  const setupLines: string[] = [];
  if (project.setupScript?.trim()) setupLines.push(`Setup script: ${firstLine(project.setupScript)}`);
  if (project.copyOnCreate.length) setupLines.push(`Copied in: ${project.copyOnCreate.join(', ')}`);

  return (
    <Dialog
      className="dlg-dialog"
      key="form"
      title={`New worktree · ${project.name}`}
      onClose={close}
      footer={
        <>
          <button type="button" className="btn ghost" onClick={close}>
            Cancel
          </button>
          <button type="button" className="btn" disabled={!canCreate} onClick={() => void create()}>
            {busy ? <span className="spinner" aria-hidden="true" /> : null}
            {busy ? 'Creating...' : 'Create worktree'}
          </button>
        </>
      }
    >
      {!isGitRepo ? (
        <Note tone="warn" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          Worktrees need a git repository, and this project is a plain folder.
        </Note>
      ) : null}

      <Field
        label="Name"
        optional
        hint={
          mode === 'new'
            ? `Also names the folder and the branch${branchPrefix ? ` (${branchPrefix}name)` : ''}. Generated when empty.`
            : 'Names the folder. Generated when empty.'
        }
      >
        <input
          className="input"
          data-autofocus
          value={name}
          onChange={(event) => setName(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Enter') {
              event.preventDefault();
              void create();
            }
          }}
          placeholder="login-fix"
          maxLength={120}
          autoComplete="off"
          autoCapitalize="off"
          spellCheck={false}
          disabled={busy || !isGitRepo}
        />
      </Field>

      <Field label="Branch" as="group" error={branches.error ? 'Could not load the branches.' : null}>
        <Segmented<Mode>
          value={mode}
          onChange={setMode}
          ariaLabel="Branch"
          options={[
            { value: 'new', label: 'New branch from', disabled: !isGitRepo },
            { value: 'existing', label: 'Existing branch', disabled: !isGitRepo },
          ]}
        />
        <div className="dlg-sub">
          {mode === 'new' ? (
            <SelectField
              value={activeBase}
              options={baseOptions}
              onChange={setBaseBranch}
              ariaLabel="Base branch"
              placeholder={branches.loading ? 'Loading...' : 'Current branch'}
              loading={branches.loading}
              disabled={busy || !isGitRepo}
              mono
              emptyText="No branches found"
            />
          ) : (
            <>
              <SelectField
                value={activeExisting}
                options={existingOptions}
                onChange={setExistingBranch}
                ariaLabel="Existing branch"
                placeholder={branches.loading ? 'Loading...' : 'Choose a branch'}
                loading={branches.loading}
                disabled={busy || !isGitRepo}
                mono
                emptyText="Every branch is already checked out"
              />
              <span className="field-hint">Branches that are already checked out are not listed.</span>
            </>
          )}
        </div>
      </Field>

      <div className="dlg-facts">
        <div>
          Created under <span className="mono">{worktreeRoot}</span>. The project's setup script and copy-on-create
          files apply.
        </div>
        {setupLines.length ? (
          setupLines.map((line) => (
            <div key={line} className="mono truncate">
              {line}
            </div>
          ))
        ) : (
          <div>This project has no setup script and nothing to copy yet. Both are set in the project settings.</div>
        )}
      </div>
    </Dialog>
  );
}

function firstLine(script: string): string {
  const lines = script.trim().split(/\r?\n/);
  const first = lines[0] ?? '';
  return lines.length > 1 ? `${first} (+${lines.length - 1} more lines)` : first;
}
