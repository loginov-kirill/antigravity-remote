import { useState } from 'react';
import { Columns3, Plus, Trash2 } from 'lucide-react';
import { PRODUCT_NAME, type ComparisonVariant, type Effort, type Id } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { ModelPicker } from '../../components/ModelPicker.tsx';
import { guard, selectSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useData, useProject } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { Field, Note, SectionLabel } from '../dialogs/parts.tsx';
import './comparisons.css';

interface Run {
  key: number;
  model: string | null;
  effort: Effort | null;
}

let runSeq = 0;
const newRun = (model: string | null): Run => ({ key: ++runSeq, model, effort: null });

/**
 * Start the same prompt as several runs, each in its own worktree, so two
 * models or two efforts can be judged on one task.
 */
export function CompareDialog({ projectId }: { projectId: Id }) {
  const project = useProject(projectId);
  const defaultModel = useData((s) => s.settings.defaultModel);
  const close = () => ui().closeDialog();
  const [prompt, setPrompt] = useState('');
  const [runs, setRuns] = useState<Run[]>(() => [newRun('opus'), newRun('sonnet')]);
  const [busy, setBusy] = useState(false);

  if (!project) {
    return (
      <Dialog className="dlg-dialog" title="Compare runs" onClose={close}>
        <div className="empty-state">This project is no longer in {PRODUCT_NAME}.</div>
      </Dialog>
    );
  }

  const ready = prompt.trim().length > 0 && runs.length >= 2 && project.isGitRepo;

  const start = async () => {
    if (!ready || busy) return;
    setBusy(true);
    const variants: ComparisonVariant[] = runs.map((run) => ({ model: run.model, effort: run.effort }));
    const result = await guard(api.comparisons.create({ projectId, prompt: prompt.trim(), variants }), 'Could not start the runs');
    setBusy(false);
    if (!result) return;
    close();
    const first = result.sessions[0];
    if (first) selectSession(first.id);
  };

  return (
    <Dialog
      className="dlg-dialog"
      title={`Compare runs · ${project.name}`}
      width={600}
      onClose={close}
      footer={
        <>
          <span className="dlg-foot-status">Each run gets its own worktree and branch.</span>
          <button type="button" className="btn ghost" onClick={close}>
            Cancel
          </button>
          <button type="button" className="btn" disabled={!ready || busy} onClick={() => void start()}>
            {busy ? <span className="spinner" aria-hidden="true" /> : <Columns3 size={13} aria-hidden="true" />}
            {busy ? 'Starting...' : `Start ${runs.length} runs`}
          </button>
        </>
      }
    >
      {!project.isGitRepo ? (
        <Note tone="warn">This folder is not a git repository, so the runs have nowhere separate to work.</Note>
      ) : null}
      <Field label="Prompt" hint="The same text goes to every run.">
        <textarea
          className="textarea"
          rows={4}
          value={prompt}
          data-autofocus
          placeholder="Add a cache to the pricing endpoint and cover it with tests."
          onChange={(event) => setPrompt(event.target.value)}
          disabled={busy}
        />
      </Field>

      <div className="dlg-section-head">
        <SectionLabel>Runs ({runs.length})</SectionLabel>
        <button
          type="button"
          className="btn ghost sm"
          disabled={runs.length >= 4 || busy}
          onClick={() => setRuns((current) => [...current, newRun(defaultModel)])}
        >
          <Plus size={12} aria-hidden="true" />
          Add run
        </button>
      </div>
      <ul className="dlg-card-list">
        {runs.map((run, index) => (
          <li key={run.key} className="cmp-run">
            <span className="cmp-run-tag mono">{String.fromCharCode(65 + index)}</span>
            <ModelPicker
              model={run.model}
              effort={run.effort}
              placement="bottom-start"
              disabled={busy}
              onChange={(next) =>
                setRuns((current) =>
                  current.map((one) => (one.key === run.key ? { ...one, model: next.model, effort: next.effort } : one)),
                )
              }
            />
            <span className="cmp-run-space" />
            <button
              type="button"
              className="icon-btn sm"
              aria-label={`Remove run ${String.fromCharCode(65 + index)}`}
              title="Remove run"
              disabled={runs.length <= 2 || busy}
              onClick={() => setRuns((current) => current.filter((one) => one.key !== run.key))}
            >
              <Trash2 size={14} />
            </button>
          </li>
        ))}
      </ul>
    </Dialog>
  );
}
