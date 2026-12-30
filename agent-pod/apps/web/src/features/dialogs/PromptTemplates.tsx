import { memo, useState } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import type { Project, PromptTemplate } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useData } from '../../state/store.ts';
import { SectionLabel } from './parts.tsx';

/** A draft row. A template that was never saved has no id yet. */
interface Row {
  key: string;
  id: string;
  name: string;
  text: string;
}

let rowSeq = 0;

function toRows(templates: readonly PromptTemplate[] | undefined): Row[] {
  return (templates ?? []).map((template) => ({ key: template.id, id: template.id, name: template.name, text: template.text }));
}

/** Rows ready to be stored: named, non-empty, in the order they are shown. */
export function toTemplates(rows: readonly Row[]): PromptTemplate[] {
  const out: PromptTemplate[] = [];
  for (const row of rows) {
    const name = row.name.trim();
    const text = row.text.trim();
    if (!name || !text) continue;
    out.push({ id: row.id, name, text });
  }
  return out;
}

function sameTemplates(a: readonly PromptTemplate[], b: readonly PromptTemplate[]): boolean {
  return a.length === b.length && a.every((one, index) => one.name === b[index]?.name && one.text === b[index]?.text);
}

/**
 * The prompts saved for a project, edited as a short list. They show up in the
 * composer of every session of this project.
 */
export const PromptTemplates = memo(function PromptTemplates({ project }: { project: Project }) {
  const [rows, setRows] = useState<Row[]>(() => toRows(project.promptTemplates));
  const [saving, setSaving] = useState(false);

  const next = toTemplates(rows);
  const dirty = !sameTemplates(next, project.promptTemplates ?? []);
  const incomplete = rows.some((row) => Boolean(row.name.trim()) !== Boolean(row.text.trim()));

  const edit = (key: string, patch: Partial<Row>) =>
    setRows((current) => current.map((row) => (row.key === key ? { ...row, ...patch } : row)));

  const save = async () => {
    if (saving) return;
    setSaving(true);
    const updated = await guard(api.projects.update(project.id, { promptTemplates: next }), 'Prompts not saved');
    setSaving(false);
    if (!updated) return;
    useData.setState((s) => ({ projects: { ...s.projects, [updated.id]: updated } }));
    setRows(toRows(updated.promptTemplates));
  };

  return (
    <>
      <div className="dlg-section-head">
        <SectionLabel>Saved prompts{next.length ? ` (${next.length})` : ''}</SectionLabel>
        <button
          type="button"
          className="btn ghost sm"
          disabled={rows.length >= 50}
          onClick={() => setRows((current) => [...current, { key: `new-${++rowSeq}`, id: '', name: '', text: '' }])}
        >
          <Plus size={12} aria-hidden="true" />
          Add prompt
        </button>
      </div>
      {rows.length === 0 ? (
        <div className="dlg-empty-line">No saved prompts. They appear in the composer of this project.</div>
      ) : (
        <ul className="dlg-card-list">
          {rows.map((row) => (
            <li key={row.key} className="dlg-tpl">
              <div className="dlg-tpl-head">
                <input
                  className="input"
                  value={row.name}
                  placeholder="Name"
                  maxLength={80}
                  aria-label="Prompt name"
                  autoComplete="off"
                  disabled={saving}
                  onChange={(event) => edit(row.key, { name: event.target.value })}
                />
                <button
                  type="button"
                  className="icon-btn sm"
                  aria-label={`Remove ${row.name || 'prompt'}`}
                  title="Remove"
                  disabled={saving}
                  onClick={() => setRows((current) => current.filter((one) => one.key !== row.key))}
                >
                  <Trash2 size={14} />
                </button>
              </div>
              <textarea
                className="textarea dlg-tpl-text"
                rows={2}
                value={row.text}
                placeholder="Review the diff and list what would break in production."
                aria-label="Prompt text"
                disabled={saving}
                onChange={(event) => edit(row.key, { text: event.target.value })}
              />
            </li>
          ))}
        </ul>
      )}
      <div className="dlg-tpl-foot">
        <span className="field-hint">
          {incomplete ? 'A prompt needs both a name and a text to be kept.' : 'Picking one puts its text in the composer.'}
        </span>
        <button type="button" className="btn sm" disabled={!dirty || saving} onClick={() => void save()}>
          {saving ? <span className="spinner" aria-hidden="true" /> : null}
          Save prompts
        </button>
      </div>
    </>
  );
});
