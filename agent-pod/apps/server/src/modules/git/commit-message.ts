import type { FileChangeStatus, FileDiff } from '@pod/protocol';

const MAX_LISTED_FILES = 60;
const MAX_DIFF_CHARS = 12_000;
const MAX_FILE_CHARS = 2_500;
const MAX_LINE_CHARS = 240;
const MAX_SUBJECT_CHARS = 100;
const MAX_BODY_LINES = 6;

const STATUS_LETTER: Record<FileChangeStatus, string> = {
  modified: 'M',
  added: 'A',
  deleted: 'D',
  renamed: 'R',
  untracked: 'A',
  conflicted: 'U',
};

function clip(line: string): string {
  return line.length > MAX_LINE_CHARS ? `${line.slice(0, MAX_LINE_CHARS)}...` : line;
}

/**
 * A compact, size-capped description of a change: the file list first (it
 * always fits), then as much of each patch as the budget allows, so one huge
 * file cannot crowd out the rest.
 */
export function describeChange(files: FileDiff[]): string {
  const listed = files.slice(0, MAX_LISTED_FILES).map((f) => {
    const name = f.oldPath ? `${f.oldPath} -> ${f.path}` : f.path;
    const counts = f.binary ? 'binary' : `+${f.insertions} -${f.deletions}`;
    return `${STATUS_LETTER[f.status]} ${name} (${counts})`;
  });
  if (files.length > MAX_LISTED_FILES) listed.push(`... and ${files.length - MAX_LISTED_FILES} more files`);

  const patches: string[] = [];
  let used = 0;
  for (const file of files) {
    if (used >= MAX_DIFF_CHARS) break;
    if (file.binary || file.hunks.length === 0) continue;
    const out: string[] = [`--- ${file.path}`];
    let size = out[0]?.length ?? 0;
    let cut = false;
    for (const hunk of file.hunks) {
      if (cut) break;
      out.push(clip(hunk.header));
      for (const line of hunk.lines) {
        const marker = line.kind === 'add' ? '+' : line.kind === 'del' ? '-' : ' ';
        const text = clip(marker + line.text);
        if (size + text.length > MAX_FILE_CHARS || used + size + text.length > MAX_DIFF_CHARS) {
          out.push('(rest of this file left out)');
          cut = true;
          break;
        }
        out.push(text);
        size += text.length + 1;
      }
    }
    used += size;
    patches.push(out.join('\n'));
  }

  const parts = [`Changed files:\n${listed.join('\n')}`];
  if (patches.length > 0) parts.push(`Diff (may be cut short):\n${patches.join('\n')}`);
  return parts.join('\n\n');
}

export function buildCommitPrompt(files: FileDiff[]): string {
  return [
    'Write a git commit message for the change described below.',
    '',
    'Rules:',
    '- First line: a Conventional Commits subject such as "fix(parser): handle empty input".',
    '  Imperative mood, at most 72 characters, no period at the end.',
    '- Add a blank line and a short body (one to three lines) only when the subject alone does not explain why.',
    '- Reply with the commit message and nothing else: no code fence, no quotes, no introduction.',
    '- Do not add trailers such as Co-authored-by or Signed-off-by.',
    '',
    describeChange(files),
  ].join('\n');
}

/**
 * Turn a model reply into a commit message: unwrap code fences and quotes,
 * drop labels and trailers, keep one subject line plus a short body.
 * Returns an empty string when nothing usable is left.
 */
export function cleanSuggestedMessage(raw: string): string {
  let text = raw.replace(/\r\n?/g, '\n').trim();
  const fenced = /```[^\n]*\n([\s\S]*?)```/.exec(text);
  if (fenced?.[1]) text = fenced[1].trim();
  text = text.replace(/^(commit message|message|subject)\s*:\s*/i, '');

  const lines = text
    .split('\n')
    .map((line) => line.trimEnd())
    .filter((line) => !/^\s*(co-authored-by|signed-off-by)\s*:/i.test(line) && !/generated with/i.test(line));
  while (lines.length > 0 && !lines[0]?.trim()) lines.shift();

  let subject = (lines.shift() ?? '').trim();
  const wrapped = /^(["'`])(.*)\1$/.exec(subject);
  if (wrapped?.[2]) subject = wrapped[2].trim();
  subject = subject.replace(/^[-*#]+\s+/, '').replace(/\.$/, '');
  if (subject.length > MAX_SUBJECT_CHARS) {
    const cut = subject.lastIndexOf(' ', MAX_SUBJECT_CHARS);
    subject = subject.slice(0, cut > 40 ? cut : MAX_SUBJECT_CHARS);
  }
  if (!subject) return '';

  while (lines.length > 0 && !lines[0]?.trim()) lines.shift();
  while (lines.length > 0 && !lines[lines.length - 1]?.trim()) lines.pop();
  const body = lines.slice(0, MAX_BODY_LINES).join('\n').trim();
  return body ? `${subject}\n\n${body}` : subject;
}

const isDocs = (path: string) => /\.(md|mdx|rst|adoc)$/i.test(path);
const isTest = (path: string) => /(^|\/)(tests?|__tests__|spec)\//i.test(path) || /\.(test|spec)\.[a-z]+$/i.test(path);

function commonDir(paths: string[]): string {
  const first = paths[0];
  if (!first) return '';
  let parts = first.split('/').slice(0, -1);
  for (const path of paths.slice(1)) {
    const other = path.split('/').slice(0, -1);
    let same = 0;
    while (same < parts.length && same < other.length && parts[same] === other[same]) same++;
    parts = parts.slice(0, same);
  }
  return parts.join('/');
}

const baseName = (path: string) => path.split('/').pop() || path;

/**
 * A commit message built from file names alone, for when no model answer is
 * available. The same change always gives the same message.
 */
export function fallbackCommitMessage(files: { path: string; status: FileChangeStatus }[]): string {
  const paths = [...new Set(files.map((f) => f.path))].sort();
  if (paths.length === 0) return 'chore: update files';

  const type = paths.every(isDocs) ? 'docs' : paths.every(isTest) ? 'test' : 'chore';
  const statuses = new Set(files.map((f) => f.status));
  const only = (...wanted: FileChangeStatus[]) => [...statuses].every((s) => wanted.includes(s));
  const verb = only('added', 'untracked') ? 'add' : only('deleted') ? 'remove' : only('renamed') ? 'rename' : 'update';

  const names = paths.map(baseName);
  let what: string;
  if (paths.length === 1) what = paths[0] ?? '';
  else if (paths.length === 2) what = `${names[0]} and ${names[1]}`;
  else if (paths.length === 3) what = `${names[0]}, ${names[1]} and ${names[2]}`;
  else {
    const dir = commonDir(paths);
    what = dir ? `${paths.length} files in ${dir}` : `${paths.length} files`;
  }
  return `${type}: ${verb} ${what}`;
}
