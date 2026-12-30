import { memo, useMemo } from 'react';
import { CopyButton } from './CopyButton.tsx';
import { DiffView } from './DiffView.tsx';
import { toolInputView } from './toolView.ts';

export interface ToolInputProps {
  name: string;
  input: unknown;
  diff: string | null;
}

/** A tool input in its readable form: command, diff, path or key / value pairs. */
export const ToolInput = memo(function ToolInput({ name, input, diff }: ToolInputProps) {
  const view = useMemo(() => toolInputView(name, input, diff), [name, input, diff]);

  switch (view.kind) {
    case 'command':
      return (
        <div className="chat-command">
          <pre className="chat-pre">
            <span className="chat-command-prompt" aria-hidden="true">
              ${' '}
            </span>
            {view.command}
          </pre>
          <CopyButton className="chat-copy chat-command-copy" label="Copy command" getText={() => view.command} />
          {view.note ? <div className="chat-detail-note">{view.note}</div> : null}
        </div>
      );
    case 'diff':
      return <DiffView diff={view.diff} />;
    case 'path':
      return (
        <div className="chat-path">
          <span className="mono">{view.path}</span>
          {view.detail ? <span className="chat-path-detail">{view.detail}</span> : null}
        </div>
      );
    case 'fields':
      return (
        <dl className="chat-fields">
          {view.fields.map((field) => (
            <div key={field.key} className={`chat-field${field.block ? ' is-block' : ''}`}>
              <dt>{field.key}</dt>
              <dd>
                {field.value}
                {field.truncated ? <span className="chat-detail-note"> ... cut</span> : null}
              </dd>
            </div>
          ))}
        </dl>
      );
    case 'none':
      return null;
  }
});
