import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import { TriangleAlert } from 'lucide-react';
import type { CreateAutomationBody, Effort, Id, PermissionMode, Project } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { ModelPicker } from '../../components/ModelPicker.tsx';
import { PermissionPicker } from '../../components/PermissionPicker.tsx';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { isUserProject } from '../../lib/sessions.ts';
import { data, useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import {
  DAY_CHIPS,
  EVERY_DAY,
  MAX_NAME_LENGTH,
  MIN_INTERVAL_MINUTES,
  WEEKDAYS,
  draftFromSchedule,
  sameWeekdays,
  scheduleFromDraft,
  scheduleToWords,
  toggleWeekday,
  validateAutomation,
  type AutomationErrors,
  type AutomationField,
  type IntervalUnit,
  type ScheduleDraft,
} from './schedule.ts';
import { Switch } from './Switch.tsx';
import './automations.css';

export interface AutomationDialogProps {
  /** Edit this automation. Omit to create a new one. */
  automationId?: Id;
  /** Preselect a project when creating. */
  projectId?: Id;
  onClose(): void;
}

interface FormState {
  projectId: Id | null;
  name: string;
  prompt: string;
  schedule: ScheduleDraft;
  useWorktree: boolean;
  model: string | null;
  effort: Effort | null;
  permissionMode: PermissionMode;
  enabled: boolean;
}

const SCHEDULE_TYPES: readonly { id: ScheduleDraft['type']; label: string }[] = [
  { id: 'manual', label: 'Manual' },
  { id: 'interval', label: 'Interval' },
  { id: 'daily', label: 'Daily' },
];

const UNITS: readonly { id: IntervalUnit; label: string }[] = [
  { id: 'minutes', label: 'minutes' },
  { id: 'hours', label: 'hours' },
];

function byName(a: Project, b: Project): number {
  return a.name.localeCompare(b.name, undefined, { sensitivity: 'base' });
}

/** Model, effort and permission mode a new automation starts with in a project. */
function projectDefaults(projectId: Id | null): Pick<FormState, 'model' | 'effort' | 'permissionMode' | 'useWorktree'> {
  const state = data();
  const project = projectId ? state.projects[projectId] : undefined;
  return {
    model: project?.defaultModel ?? state.settings.defaultModel,
    effort: project?.defaultEffort ?? state.settings.defaultEffort,
    permissionMode: project?.defaultPermissionMode ?? state.settings.defaultPermissionMode,
    useWorktree: Boolean(project?.isGitRepo) && state.settings.worktreeByDefault,
  };
}

function initialForm(automationId: Id | undefined, projectId: Id | undefined): FormState {
  const state = data();
  const existing = automationId ? state.automations[automationId] : undefined;
  if (existing) {
    return {
      projectId: existing.projectId,
      name: existing.name,
      prompt: existing.prompt,
      schedule: draftFromSchedule(existing.schedule),
      useWorktree: existing.useWorktree,
      model: existing.model,
      effort: existing.effort,
      permissionMode: existing.permissionMode,
      enabled: existing.enabled,
    };
  }
  const selected = ui().selectedSessionId;
  const fromSelection = selected ? state.sessions[selected]?.projectId : undefined;
  const first = Object.values(state.projects).filter(isUserProject).sort(byName)[0]?.id;
  const candidates = [projectId, fromSelection, first];
  const startProject = candidates.find((id) => id && state.projects[id] && isUserProject(state.projects[id])) ?? null;
  return {
    projectId: startProject,
    name: '',
    prompt: '',
    schedule: draftFromSchedule(null),
    enabled: true,
    ...projectDefaults(startProject),
  };
}

interface FieldProps {
  label: string;
  htmlFor?: string;
  labelId?: string;
  error?: string;
  errorId?: string;
  hint?: ReactNode;
  children: ReactNode;
}

function Field({ label, htmlFor, labelId, error, errorId, hint, children }: FieldProps) {
  return (
    <div className="auto-field">
      {htmlFor ? (
        <label className="field-label" htmlFor={htmlFor}>
          {label}
        </label>
      ) : (
        <div className="field-label" id={labelId}>
          {label}
        </div>
      )}
      {children}
      {error ? (
        <div className="auto-error" id={errorId} role="alert">
          {error}
        </div>
      ) : hint ? (
        <div className="field-hint">{hint}</div>
      ) : null}
    </div>
  );
}

/** Create or edit an automation. */
export function AutomationDialog({ automationId, projectId, onClose }: AutomationDialogProps) {
  const editing = Boolean(automationId);
  const exists = useData((s) => (automationId ? Boolean(s.automations[automationId]) : true));
  const projects = useData((s) => s.projects);
  const [form, setForm] = useState<FormState>(() => initialForm(automationId, projectId));
  const [showErrors, setShowErrors] = useState(false);
  const [saving, setSaving] = useState(false);
  // Once the user picks a model or a mode, changing the project must not replace the choice.
  const optionsTouched = useRef(false);
  const uid = useId();
  const id = (name: string) => `${uid}-${name}`;

  // Deleted on another device while the editor was open.
  useEffect(() => {
    if (!exists) onClose();
  }, [exists, onClose]);

  const projectList = useMemo(() => Object.values(projects).sort(byName), [projects]);
  const project = form.projectId ? projects[form.projectId] : undefined;
  const isGitRepo = Boolean(project?.isGitRepo);

  const allErrors = useMemo(
    () => validateAutomation({ projectId: project ? form.projectId : null, name: form.name, prompt: form.prompt, schedule: form.schedule }),
    [project, form.projectId, form.name, form.prompt, form.schedule],
  );
  const errors: AutomationErrors = showErrors ? allErrors : {};
  const schedule = useMemo(() => scheduleFromDraft(form.schedule), [form.schedule]);

  const patch = (next: Partial<FormState>) => setForm((current) => ({ ...current, ...next }));
  const patchSchedule = (next: Partial<ScheduleDraft>) =>
    setForm((current) => ({ ...current, schedule: { ...current.schedule, ...next } }));

  const changeProject = (nextId: Id) => {
    if (optionsTouched.current) {
      const nextIsGit = Boolean(projects[nextId]?.isGitRepo);
      setForm((current) => ({ ...current, projectId: nextId, useWorktree: current.useWorktree && nextIsGit }));
    } else {
      patch({ projectId: nextId, ...projectDefaults(nextId) });
    }
  };

  const save = async () => {
    setShowErrors(true);
    const firstError = (Object.keys(allErrors) as AutomationField[])[0];
    if (firstError || !schedule.ok || !form.projectId) {
      const target = firstError ? document.getElementById(id(firstError)) : null;
      target?.focus();
      return;
    }
    setSaving(true);
    const body: CreateAutomationBody = {
      projectId: form.projectId,
      name: form.name.trim(),
      prompt: form.prompt.trim(),
      schedule: schedule.schedule,
      useWorktree: form.useWorktree && isGitRepo,
      model: form.model,
      effort: form.effort,
      permissionMode: form.permissionMode,
      enabled: form.enabled,
    };
    let saved;
    if (automationId) {
      const { projectId: _fixed, ...changes } = body;
      saved = await guard(api.automations.update(automationId, changes), 'Could not save the automation');
    } else {
      saved = await guard(api.automations.create(body), 'Could not create the automation');
    }
    setSaving(false);
    if (!saved) return;
    // Do not wait for the event: the list should show the change the moment the dialog closes.
    data().applyEvent({ type: 'automation.upsert', automation: saved });
    onClose();
  };

  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
      event.preventDefault();
      void save();
    }
  };

  if (!projectList.length) {
    return (
      <Dialog
        title="New automation"
        onClose={onClose}
        width={460}
        footer={
          <>
            <button type="button" className="btn sec" onClick={onClose}>
              Cancel
            </button>
            <button type="button" className="btn" onClick={() => ui().openDialog({ kind: 'add-project' })}>
              Add project
            </button>
          </>
        }
      >
        <p className="auto-dialog-note">An automation runs inside a project. Add a project first.</p>
      </Dialog>
    );
  }

  const days = form.schedule.weekdays;
  const everyDay = sameWeekdays(days, EVERY_DAY);
  const weekdaysOnly = sameWeekdays(days, WEEKDAYS);

  return (
    <Dialog
      title={editing ? 'Edit automation' : 'New automation'}
      onClose={onClose}
      width={580}
      footer={
        <>
          <button type="button" className="btn sec" onClick={onClose}>
            Cancel
          </button>
          <button type="button" className="btn" onClick={() => void save()} disabled={saving}>
            {saving ? <span className="spinner" /> : null}
            {editing ? 'Save changes' : 'Create automation'}
          </button>
        </>
      }
    >
      <div className="auto-form" onKeyDown={onKeyDown}>
        <Field
          label="Project"
          htmlFor={id('project')}
          error={errors.project}
          errorId={id('project-error')}
          hint={editing ? 'An automation stays in the project it was created in.' : undefined}
        >
          <select
            id={id('project')}
            className="select"
            value={project ? (form.projectId ?? '') : ''}
            disabled={editing}
            aria-invalid={Boolean(errors.project)}
            aria-describedby={errors.project ? id('project-error') : undefined}
            onChange={(event) => changeProject(event.target.value)}
          >
            {project ? null : <option value="">{editing ? 'Removed project' : 'Choose a project'}</option>}
            {projectList.map((p) => (
              <option key={p.id} value={p.id}>
                {p.name}
              </option>
            ))}
          </select>
        </Field>

        <Field label="Name" htmlFor={id('name')} error={errors.name} errorId={id('name-error')}>
          <input
            id={id('name')}
            className="input"
            data-autofocus={editing ? undefined : true}
            value={form.name}
            maxLength={MAX_NAME_LENGTH}
            placeholder="Nightly dependency check"
            autoComplete="off"
            aria-invalid={Boolean(errors.name)}
            aria-describedby={errors.name ? id('name-error') : undefined}
            onChange={(event) => patch({ name: event.target.value })}
          />
        </Field>

        <Field
          label="Prompt"
          htmlFor={id('prompt')}
          error={errors.prompt}
          errorId={id('prompt-error')}
          hint="Sent as the first message of a fresh session on every run."
        >
          <textarea
            id={id('prompt')}
            className="textarea auto-prompt"
            rows={6}
            value={form.prompt}
            placeholder="Check for outdated dependencies and open a pull request with the safe updates."
            aria-invalid={Boolean(errors.prompt)}
            aria-describedby={errors.prompt ? id('prompt-error') : undefined}
            onChange={(event) => patch({ prompt: event.target.value })}
          />
        </Field>

        <Field
          label="Schedule"
          labelId={id('schedule-label')}
          error={errors.interval ?? errors.time ?? errors.weekdays}
          errorId={id('schedule-error')}
          hint={
            form.schedule.type === 'manual'
              ? 'Runs only when you press Run now.'
              : schedule.ok
                ? scheduleToWords(schedule.schedule)
                : undefined
          }
        >
          <div className="segmented auto-seg" role="radiogroup" aria-labelledby={id('schedule-label')}>
            {SCHEDULE_TYPES.map((type) => (
              <button
                key={type.id}
                type="button"
                role="radio"
                aria-checked={form.schedule.type === type.id}
                className={form.schedule.type === type.id ? 'active' : undefined}
                onClick={() => patchSchedule({ type: type.id })}
              >
                {type.label}
              </button>
            ))}
          </div>

          {form.schedule.type === 'interval' ? (
            <div className="auto-inline">
              <label htmlFor={id('interval')} className="auto-inline-label">
                Every
              </label>
              <input
                id={id('interval')}
                className="input auto-num mono"
                inputMode="numeric"
                pattern="[0-9]*"
                autoComplete="off"
                value={form.schedule.amount}
                aria-invalid={Boolean(errors.interval)}
                aria-describedby={errors.interval ? id('schedule-error') : undefined}
                onChange={(event) => patchSchedule({ amount: event.target.value.replace(/[^\d]/g, '').slice(0, 5) })}
              />
              <div className="segmented auto-unit" role="radiogroup" aria-label="Interval unit">
                {UNITS.map((unit) => (
                  <button
                    key={unit.id}
                    type="button"
                    role="radio"
                    aria-checked={form.schedule.unit === unit.id}
                    className={form.schedule.unit === unit.id ? 'active' : undefined}
                    onClick={() => patchSchedule({ unit: unit.id })}
                  >
                    {unit.label}
                  </button>
                ))}
              </div>
              <span className="auto-inline-note">Minimum {MIN_INTERVAL_MINUTES} minutes</span>
            </div>
          ) : null}

          {form.schedule.type === 'daily' ? (
            <>
              <div className="auto-inline">
                <label htmlFor={id('time')} className="auto-inline-label">
                  At
                </label>
                <input
                  id={id('time')}
                  type="time"
                  className="input auto-time mono"
                  value={form.schedule.time}
                  aria-invalid={Boolean(errors.time)}
                  aria-describedby={errors.time ? id('schedule-error') : undefined}
                  onChange={(event) => patchSchedule({ time: event.target.value })}
                />
                <button
                  type="button"
                  className={`chip auto-shortcut${everyDay ? ' active' : ''}`}
                  aria-pressed={everyDay}
                  onClick={() => patchSchedule({ weekdays: [...EVERY_DAY] })}
                >
                  Every day
                </button>
                <button
                  type="button"
                  className={`chip auto-shortcut${weekdaysOnly ? ' active' : ''}`}
                  aria-pressed={weekdaysOnly}
                  onClick={() => patchSchedule({ weekdays: [...WEEKDAYS] })}
                >
                  Weekdays
                </button>
              </div>
              <div className="auto-days" id={id('weekdays')} tabIndex={-1} role="group" aria-label="Days of the week">
                {DAY_CHIPS.map((chip) => {
                  const on = days.includes(chip.day);
                  return (
                    <button
                      key={chip.day}
                      type="button"
                      className={`chip auto-day${on ? ' active' : ''}`}
                      aria-pressed={on}
                      aria-label={chip.long}
                      onClick={() => patchSchedule({ weekdays: toggleWeekday(days, chip.day) })}
                    >
                      {chip.short}
                    </button>
                  );
                })}
              </div>
            </>
          ) : null}
        </Field>

        <div className="auto-pair">
          <Field label="Model" labelId={id('model-label')}>
            <ModelPicker
              variant="field"
              placement="top-start"
              model={form.model}
              effort={form.effort}
              onChange={(next) => {
                optionsTouched.current = true;
                patch(next);
              }}
            />
          </Field>
          <Field label="Permissions" labelId={id('mode-label')}>
            <PermissionPicker
              variant="field"
              placement="top-start"
              mode={form.permissionMode}
              onChange={(permissionMode) => {
                optionsTouched.current = true;
                patch({ permissionMode });
              }}
            />
          </Field>
        </div>

        {form.permissionMode === 'default' ? (
          <div className="auto-warn" role="note">
            <TriangleAlert size={14} aria-hidden="true" />
            <span>
              Ask stops an unattended run at the first permission prompt and waits for you. Use{' '}
              <button
                type="button"
                className="auto-warn-link"
                onClick={() => {
                  optionsTouched.current = true;
                  patch({ permissionMode: 'acceptEdits' });
                }}
              >
                Accept edits
              </button>{' '}
              or{' '}
              <button
                type="button"
                className="auto-warn-link"
                onClick={() => {
                  optionsTouched.current = true;
                  patch({ permissionMode: 'auto' });
                }}
              >
                Auto
              </button>{' '}
              instead.
            </span>
          </div>
        ) : form.permissionMode === 'plan' ? (
          <div className="auto-warn" role="note">
            <TriangleAlert size={14} aria-hidden="true" />
            <span>Plan stops an unattended run until you approve the plan.</span>
          </div>
        ) : null}

        <div className="auto-toggles">
          <div className={`auto-toggle${isGitRepo ? '' : ' auto-toggle-off'}`}>
            <div className="auto-toggle-text">
              <div id={id('worktree-label')}>Run each time in a fresh worktree</div>
              <div className="field-hint">
                {isGitRepo
                  ? 'Keeps every run apart from the main checkout and from other runs.'
                  : 'Needs a project that is a git repository.'}
              </div>
            </div>
            <Switch
              checked={form.useWorktree && isGitRepo}
              disabled={!isGitRepo}
              labelledBy={id('worktree-label')}
              onChange={(useWorktree) => patch({ useWorktree })}
            />
          </div>
          <div className="auto-toggle">
            <div className="auto-toggle-text">
              <div id={id('enabled-label')}>Enabled</div>
              <div className="field-hint">
                {form.schedule.type === 'manual'
                  ? 'A manual automation only runs when you start it.'
                  : 'Turn off to keep the automation without running it on schedule.'}
              </div>
            </div>
            <Switch checked={form.enabled} labelledBy={id('enabled-label')} onChange={(enabled) => patch({ enabled })} />
          </div>
        </div>
      </div>
    </Dialog>
  );
}
