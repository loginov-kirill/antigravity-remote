import { ArrowLeft, ChevronLeft, PanelLeft } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { selectSession } from '../../lib/actions.ts';
import { hotkeyLabel } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { InboxList } from './InboxList.tsx';
import './inbox.css';

export interface InboxScreenProps {
  onBack(): void;
  variant: 'desktop' | 'phone';
}

/** The inbox screen: a top bar in the style of the other full-page views, and the list under it. */
export function InboxScreen({ onBack, variant }: InboxScreenProps) {
  const waiting = useData((s) => s.requests.length);
  const sidebarCollapsed = useUi((s) => s.sidebarCollapsed);
  const open = (id: Id) => selectSession(id);

  return (
    <section className={`ib-view ib-${variant}`} aria-label="Inbox">
      <header className={`ib-top drag-region${variant === 'desktop' && sidebarCollapsed ? ' ib-top-edge' : ''}`}>
        {variant === 'desktop' && sidebarCollapsed ? (
          <button type="button" className="icon-btn" aria-label="Show sidebar" onClick={() => ui().toggleSidebar()}>
            <PanelLeft size={16} />
          </button>
        ) : null}
        {variant === 'desktop' ? (
          <button type="button" className="btn ghost ib-back" onClick={onBack}>
            <ArrowLeft size={14} />
            Sessions
          </button>
        ) : (
          <button type="button" className="icon-btn ib-back-phone" aria-label="Back" onClick={onBack}>
            <ChevronLeft size={20} />
          </button>
        )}
        <h1 className="ib-title truncate">
          Inbox
          {waiting ? <span className="count">{waiting}</span> : null}
        </h1>
        {variant === 'desktop' ? (
          <span className="ib-hint">
            <span className="kbd">{hotkeyLabel('mod+i')}</span> opens and closes this
          </span>
        ) : null}
      </header>
      <div className="ib-scroll">
        <div className="ib-body">
          <InboxList onOpen={open} phone={variant === 'phone'} />
        </div>
      </div>
    </section>
  );
}
