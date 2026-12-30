import { memo, useMemo, type ReactNode } from 'react';
import { Plus } from 'lucide-react';
import type { Id, Session } from '@pod/protocol';
import { markAllRead } from '../../lib/actions.ts';
import { useNow } from '../../lib/hooks.ts';
import { buildActiveModel } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { InboxList } from '../inbox/InboxList.tsx';
import { rowTime } from './lists.ts';
import { SessionRow } from './SessionRow.tsx';

export interface TabProps {
  onOpen(id: Id): void;
  onMenu(id: Id): void;
}

interface SectionProps {
  title: string;
  tone?: 'completed';
  action?: ReactNode;
  children: ReactNode;
}

function Section({ title, tone, action, children }: SectionProps) {
  return (
    <section className="m-section" aria-label={title}>
      <div className={`m-section-head${tone ? ` m-section-${tone}` : ''}`}>
        <h2 className="m-section-title">{title}</h2>
        {action}
      </div>
      {children}
    </section>
  );
}

/** What needs attention now, what finished unseen, and what was touched recently. */
export const ActiveTab = memo(function ActiveTab({ onOpen, onMenu }: TabProps) {
  const sessions = useData((s) => s.sessions);
  const projects = useData((s) => s.projects);
  const engineFilter = useUi((s) => s.engineFilter);
  const now = useNow();
  const model = useMemo(() => buildActiveModel(Object.values(sessions), 40, engineFilter), [sessions, engineFilter]);

  const rows = (list: Session[]) =>
    list.map((session) => (
      <SessionRow
        key={session.id}
        session={session}
        projectName={projects[session.projectId]?.name ?? ''}
        time={rowTime(session, now)}
        onOpen={onOpen}
        onMenu={onMenu}
      />
    ));

  const nothingYet = !model.active.length && !model.completed.length && !model.recent.length;
  const waiting = useData((s) => s.requests.length);

  return (
    <>
      {waiting > 0 ? (
        <Section title={`Answer here (${waiting})`}>
          <div className="m-inbox">
            <InboxList onOpen={onOpen} hideEmpty phone />
          </div>
        </Section>
      ) : null}

      <Section title={`Active (${model.active.length})`}>
        {model.active.length ? rows(model.active) : <p className="m-quiet">No active agents</p>}
      </Section>

      {model.completed.length ? (
        <Section
          title={`Completed (${model.completed.length})`}
          tone="completed"
          action={
            <button type="button" className="m-pill-btn" onClick={() => void markAllRead()}>
              Mark all read
            </button>
          }
        >
          {rows(model.completed)}
        </Section>
      ) : null}

      {model.recent.length ? <Section title={`Recent (${model.recent.length})`}>{rows(model.recent)}</Section> : null}

      {nothingYet ? (
        <div className="m-start">
          <button type="button" className="btn sec lg" onClick={() => ui().openDialog({ kind: 'new-session' })}>
            <Plus size={15} />
            New session
          </button>
        </div>
      ) : null}
    </>
  );
});
