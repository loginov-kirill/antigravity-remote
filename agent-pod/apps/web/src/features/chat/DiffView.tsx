import { memo, useMemo, useState } from 'react';
import { diffFilePath, parseUnifiedDiff } from './diff.ts';

export interface DiffViewProps {
  /** A unified diff string. */
  diff: string;
  /** Rows rendered before "Show all" is needed. */
  maxRows?: number;
}

/** A compact inline rendering of a unified diff: line numbers, a colored bar and the text. */
export const DiffView = memo(function DiffView({ diff, maxRows = 300 }: DiffViewProps) {
  const parsed = useMemo(() => parseUnifiedDiff(diff), [diff]);
  const [showAll, setShowAll] = useState(false);

  if (!parsed.files.length) {
    // Not a diff we understand (binary, or free text): show it as it is.
    return <pre className="chat-pre">{diff}</pre>;
  }

  const total = parsed.files.reduce((sum, file) => sum + file.hunks.reduce((n, hunk) => n + hunk.lines.length + 1, 0), 0);
  let budget = showAll ? Number.POSITIVE_INFINITY : maxRows;
  const digits = Math.max(2, String(parsed.maxLineNo).length);

  return (
    <div className="chat-diff" style={{ '--chat-diff-digits': digits } as React.CSSProperties}>
      <div className="chat-diff-scroll">
        <div className="chat-diff-body">
          {parsed.files.map((file, fileIndex) => {
            if (budget <= 0) return null;
            const path = diffFilePath(file);
            return (
              <div key={fileIndex} className="chat-diff-file">
                {parsed.files.length > 1 && path ? <div className="chat-diff-path">{path}</div> : null}
                {file.hunks.map((hunk, hunkIndex) => {
                  if (budget <= 0) return null;
                  const lines = hunk.lines.slice(0, budget);
                  budget -= lines.length + 1;
                  return (
                    <div key={hunkIndex}>
                      {hunk.header && file.hunks.length > 1 ? <div className="chat-diff-hunk">{hunk.header}</div> : null}
                      {lines.map((line, lineIndex) => (
                        <div key={lineIndex} className="chat-diff-line" data-kind={line.kind}>
                          <span className="chat-diff-no">{line.oldNo ?? ''}</span>
                          <span className="chat-diff-no">{line.newNo ?? ''}</span>
                          <span className="chat-diff-mark" aria-hidden="true">
                            {line.kind === 'add' ? '+' : line.kind === 'del' ? '-' : ' '}
                          </span>
                          <span className="chat-diff-text">{line.text || ' '}</span>
                        </div>
                      ))}
                    </div>
                  );
                })}
              </div>
            );
          })}
        </div>
      </div>
      <div className="chat-diff-foot">
        <span className="chat-diff-add">+{parsed.insertions}</span>
        <span className="chat-diff-del">-{parsed.deletions}</span>
        {!showAll && total > maxRows ? (
          <button type="button" className="chat-link" onClick={() => setShowAll(true)}>
            Show all {total} lines
          </button>
        ) : null}
      </div>
    </div>
  );
});
