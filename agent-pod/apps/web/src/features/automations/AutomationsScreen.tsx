import { memo, useEffect, useMemo, useState } from 'react';
import {
  ArrowLeft,
  CalendarClock,
  ChevronLeft,
  Clock,
  GitBranch,
  GitPullRequest,
  ListTodo,
  PackageSearch,
  PanelLeft,
  Pause,
  Pencil,
  Play,
  Plus,
  Trash2,
} from 'lucide-react';
import { relativeTime, type Automation } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { guard, selectSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useNow } from '../../lib/hooks.ts';
import { modelEffortLabel, permissionModeLabel } from '../../lib/models.ts';
import { isUserProject } from '../../lib/sessions.ts';
import { data, useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { groupAutomations, nextRunText, promptPreview, runCountText, scheduleToWords } from './schedule.ts';
import { Switch } from './Switch.tsx';
import './automations.css';

export interface AutomationsScreenProps {
  /** Leave the screen: back to the sessions on desktop, back to the list on a phone. */
  onBack(): void;
  variant: 'desktop' | 'phone';
}

const EXPLANATION = 'A saved prompt that starts a fresh Claude Code session in a project on a schedule.';

const IDEAS = [
  {
    icon: PackageSearch,
    title: 'Nightly dependency check',
    text: 'Look for outdated or vulnerable packages every night and open a pull request with the safe updates.',
  },
  {
    icon: GitPullRequest,
    title: 'Morning pull request summary',
    text: 'On weekday mornings, list the open pull requests and what each one is waiting for.',
  },
  {
    icon: ListTodo,
    title: 'Weekly TODO cleanup',
    text: 'Once a week, go through the TODO comments, resolve the easy ones and report the rest.',
  },
] as const;

function newAutomation(): void {
  ui().openDialog({ kind: 'automation' });
}

/** The automations screen. The desktop main area and the phone both render it. */
export function AutomationsScreen({ onBack, variant }: AutomationsScreenProps) {
  const automations = useData((s) => s.automations);
  const projects = useData((s) => s.projects);
  const sidebarCollapsed = useUi((s) => s.sidebarCollapsed);
  const now = useNow();
  const groups = useMemo(() => groupAutomations(Object.values(automations), projects), [automations, projects]);
  const total = groups.reduce((sum, group) => sum + group.automations.length, 0);
  const noProjects = !Object.values(projects).some(isUserProject);

  return (
    <section className={`auto-view auto-${variant}`} aria-label="Automations">
      <header className={`auto-top drag-region${variant === 'desktop' && sidebarCollapsed ? ' auto-top-edge' : ''}`}>
        {variant === 'desktop' && sidebarCollapsed ? (
          <button type="button" className="icon-btn" aria-label="Show sidebar" onClick={() => ui().toggleSidebar()}>
            <PanelLeft size={16} />
          </button>
        ) : null}
        {variant === 'desktop' ? (
          <button type="button" className="btn ghost auto-back" onClick={onBack}>
            <ArrowLeft size={14} />
            Sessions
          </button>
        ) : (
          <button type="button" className="icon-btn auto-back-phone" aria-label="Back" onClick={onBack}>
            <ChevronLeft size={20} />
          </button>
        )}
        <h1 className="auto-title truncate">
          Automations
          {total ? <span className="count">{total}</span> : null}
        </h1>
        <button type="button" className="btn auto-new" onClick={newAutomation} disabled={noProjects}>
          <Plus size={14} />
          New automation
        </button>
      </header>

      <div className="auto-scroll">
        <div className="auto-body">
          {total === 0 ? (
            <div className="auto-empty">
              <CalendarClock className="auto-empty-icon" aria-hidden="true" />
              <h2 className="auto-empty-title">No automations yet</h2>
              <p className="auto-empty-text">
                {EXPLANATION} Use one for work that should happen without you starting it.
              </p>
              <ul className="auto-ideas">
                {IDEAS.map((idea) => (
                  <li key={idea.title} className="auto-idea">
                    <idea.icon size={16} aria-hidden="true" />
                    <div>
                      <div className="auto-idea-title">{idea.title}</div>
                      <div className="auto-idea-text">{idea.text}</div>
                    </div>
                  </li>
                ))}
              </ul>
              {noProjects ? (
                <button type="button" className="btn" onClick={() => ui().openDialog({ kind: 'add-project' })}>
                  <Plus size={14} />
                  Add a project first
                </button>
              ) : (
                <button type="button" className="btn" onClick={newAutomation}>
                  <Plus size={14} />
                  New automation
                </button>
              )}
            </div>
          ) : (
            <>
              <p className="auto-lede">{EXPLANATION}</p>
              {groups.map((group) => (
                <section key={group.projectId} className="auto-group" aria-label={group.name}>
                  <div className="auto-group-head">
                    <h2 className="auto-group-name truncate">{group.name}</h2>
                    <span className="count">{group.automations.length}</span>
                    {group.missing ? null : (
                      <button
                        type="button"
                        className="icon-btn sm auto-group-add"
                        aria-label={`New automation in ${group.name}`}
                        title="New automation here"
                        onClick={() => ui().openDialog({ kind: 'automation', projectId: group.projectId })}
                      >
                        <Plus size={14} />
                      </button>
                    )}
                  </div>
                  <div className="auto-cards">
                    {group.automations.map((automation) => (
                      <AutomationCard key={automation.id} automation={automation} now={now} orphan={group.missing} />
                    ))}
                  </div>
                </section>
              ))}
            </>
          )}
        </div>
      </div>
    </section>
  );
}

interface AutomationCardProps {
  automation: Automation;
  now: number;
  /** The project is gone, so the automation can only be deleted. */
  orphan: boolean;
}

const AutomationCard = memo(function AutomationCard({ automation, now, orphan }: AutomationCardProps) {
  const lastPhase = useData((s) => (automation.lastSessionId ? s.sessions[automation.lastSessionId]?.phase : undefined));
  const [running, setRunning] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);

  // The delete button arms for a few seconds, then goes back to rest.
  useEffect(() => {
    if (!confirmDelete) return;
    const timer = window.setTimeout(() => setConfirmDelete(false), 4000);
    return () => window.clearTimeout(timer);
  }, [confirmDelete]);

  const setEnabled = async (enabled: boolean) => {
    const before = data().automations[automation.id];
    if (!before) return;
    data().applyEvent({ type: 'automation.upsert', automation: { ...before, enabled } });
    const result = await guard(api.automations.update(automation.id, { enabled }), 'Could not update the automation');
    if (result) data().applyEvent({ type: 'automation.upsert', automation: result });
    else if (data().automations[automation.id]) data().applyEvent({ type: 'automation.upsert', automation: before });
  };

  const runNow = async () => {
    setRunning(true);
    const session = await guard(api.automations.run(automation.id), 'Could not start the run');
    setRunning(false);
    if (!session) return;
    data().mergeSession(session);
    selectSession(session.id);
  };

  const remove = async () => {
    if (!confirmDelete) {
      setConfirmDelete(true);
      return;
    }
    setConfirmDelete(false);
    await guard(api.automations.remove(automation.id), 'Could not delete the automation');
  };

  const next = nextRunText(automation, now);
  const due = next === 'Due now';
  const preview = promptPreview(automation.prompt);
  const lastRun =
    automation.lastRunAt === null
      ? null
      : relativeTime(automation.lastRunAt, now) === 'now'
        ? 'Last run just now'
        : `Last run ${relativeTime(automation.lastRunAt, now)} ago`;

  return (
    <article className={`card auto-card${automation.enabled ? '' : ' auto-card-off'}`}>
      <div className="auto-card-head">
        <h3 className="auto-card-name truncate" title={automation.name}>
          {automation.name}
        </h3>
        <Switch
          checked={automation.enabled}
          onChange={(enabled) => void setEnabled(enabled)}
          label={`${automation.name}: enabled`}
          disabled={orphan}
        />
      </div>

      <div className="auto-card-when">
        <span className="auto-when-item">
          <Clock size={13} aria-hidden="true" />
          {scheduleToWords(automation.schedule)}
        </span>
        <span className={`auto-when-item auto-next${automation.enabled ? '' : ' auto-next-paused'}${due ? ' auto-next-due' : ''}`}>
          {automation.enabled ? null : <Pause size={12} aria-hidden="true" />}
          {next}
        </span>
      </div>

      {preview ? (
        <p className="auto-card-prompt truncate" title={preview}>
          {preview}
        </p>
      ) : null}

      <div className="auto-card-foot">
        <div className="auto-card-meta">
          {lastRun && automation.lastSessionId && lastPhase ? (
            <button
              type="button"
              className="auto-last"
              onClick={() => selectSession(automation.lastSessionId)}
              title="Open the last session"
            >
              <PhaseIndicator phase={lastPhase} size={7} />
              <span>{lastRun}</span>
            </button>
          ) : lastRun ? (
            <span>{lastRun}</span>
          ) : null}
          <span>{runCountText(automation.runCount)}</span>
          <span className="truncate">
            {modelEffortLabel(automation.model, automation.effort)} · {permissionModeLabel(automation.permissionMode)}
          </span>
          {automation.useWorktree ? (
            <span className="auto-meta-icon">
              <GitBranch size={12} aria-hidden="true" />
              Fresh worktree
            </span>
          ) : null}
        </div>
        <div className="auto-card-actions">
          <button type="button" className="btn sec sm" onClick={() => void runNow()} disabled={running || orphan}>
            {running ? <span className="spinner" /> : <Play size={12} />}
            Run now
          </button>
          <button
            type="button"
            className="btn ghost sm"
            onClick={() => ui().openDialog({ kind: 'automation', automationId: automation.id })}
            disabled={orphan}
          >
            <Pencil size={12} />
            Edit
          </button>
          <button
            type="button"
            className={`btn sm ${confirmDelete ? 'danger' : 'ghost'}`}
            onClick={() => void remove()}
            onBlur={() => setConfirmDelete(false)}
          >
            <Trash2 size={12} />
            {confirmDelete ? 'Confirm delete' : 'Delete'}
          </button>
        </div>
      </div>
    </article>
  );
});
