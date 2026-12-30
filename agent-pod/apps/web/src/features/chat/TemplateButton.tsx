import { memo, useState } from 'react';
import { BookMarked, Settings2 } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { Popover } from '../../components/Popover.tsx';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { appendToDraft } from './selection.ts';

interface Props {
  sessionId: Id;
  projectId: Id;
  /** Focuses the composer after a template lands in the draft. */
  onInserted(): void;
}

/**
 * The prompts saved for this project. Picking one appends it to the draft
 * rather than sending it, so it can be edited first.
 */
export const TemplateButton = memo(function TemplateButton({ sessionId, projectId, onInserted }: Props) {
  const templates = useData((s) => s.projects[projectId]?.promptTemplates);
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState(false);
  if (!templates || templates.length === 0) return null;

  return (
    <>
      <button
        ref={setAnchor}
        type="button"
        className="chat-round"
        aria-label="Saved prompts"
        title="Saved prompts"
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={() => setOpen((value) => !value)}
      >
        <BookMarked size={14} />
      </button>
      <Popover anchor={anchor} open={open} onClose={() => setOpen(false)} placement="top-start" className="chat-tpl-pop">
        <div className="chat-tpl-head">
          <span>Saved prompts</span>
          <button
            type="button"
            className="btn ghost sm"
            onClick={() => {
              setOpen(false);
              ui().openDialog({ kind: 'project-settings', projectId });
            }}
          >
            <Settings2 size={11} aria-hidden="true" />
            Edit
          </button>
        </div>
        <ul className="chat-tpl-list">
          {templates.map((template) => (
            <li key={template.id}>
              <button
                type="button"
                className="chat-tpl-item"
                onClick={() => {
                  setOpen(false);
                  ui().setDraft(sessionId, appendToDraft(ui().drafts[sessionId] ?? '', template.text));
                  onInserted();
                }}
              >
                <span className="chat-tpl-name truncate">{template.name}</span>
                <span className="chat-tpl-text truncate">{template.text}</span>
              </button>
            </li>
          ))}
        </ul>
      </Popover>
    </>
  );
});
