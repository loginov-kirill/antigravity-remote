import { PRODUCT_NAME, type Project, type Session, type ToolItem, type TranscriptItem, type Workspace } from '@pod/protocol';

/**
 * A conversation as a Markdown document, for sharing or keeping. Written for
 * a reader: the messages in full, the work between them as a short list of
 * steps, and nothing of the agent's private thinking.
 */

function stamp(ts: number): string {
  return new Date(ts).toISOString().replace('T', ' ').slice(0, 16) + ' UTC';
}

function plural(count: number, word: string): string {
  return `${count} ${word}${count === 1 ? '' : 's'}`;
}

function stepsSection(tools: ToolItem[]): string[] {
  if (tools.length === 0) return [];
  const edits = tools.filter((tool) => tool.diff !== null).length;
  const failed = tools.filter((tool) => tool.status === 'error' || tool.status === 'denied').length;
  const head = [plural(tools.length, 'step')];
  if (edits) head.push(plural(edits, 'edit'));
  if (failed) head.push(`${failed} failed`);
  const lines = [`*${head.join(', ')}*`, ''];
  for (const tool of tools) {
    const mark = tool.status === 'error' ? ' (failed)' : tool.status === 'denied' ? ' (denied)' : '';
    lines.push(`- ${tool.summary || tool.name}${mark}`);
  }
  lines.push('');
  return lines;
}

export interface ExportInput {
  session: Session;
  project: Project | undefined;
  workspace: Workspace | undefined;
  items: readonly TranscriptItem[];
}

export function transcriptToMarkdown({ session, project, workspace, items }: ExportInput): string {
  const out: string[] = [`# ${session.title || 'Untitled session'}`, ''];
  const facts: string[] = [];
  if (project) facts.push(`Project: ${project.name}`);
  const branch = workspace?.git?.branch ?? workspace?.branch;
  if (branch) facts.push(`Branch: ${branch}`);
  if (session.model) facts.push(`Model: ${session.model}`);
  facts.push(`Started: ${stamp(session.createdAt)}`);
  facts.push(`Exported from ${PRODUCT_NAME}: ${stamp(Date.now())}`);
  out.push(facts.join(' · '), '', '---', '');

  let steps: ToolItem[] = [];
  const flushSteps = () => {
    out.push(...stepsSection(steps));
    steps = [];
  };

  for (const item of items) {
    // Work inside a subagent is the agent's business; the reader gets its outcome through the answer.
    if (item.parentToolUseId) continue;
    switch (item.kind) {
      case 'user': {
        flushSteps();
        out.push(`## You · ${stamp(item.ts)}`, '');
        if (item.text.trim()) out.push(item.text.trim(), '');
        for (const attachment of item.attachments) out.push(`*Attached: ${attachment.name}*`, '');
        break;
      }
      case 'assistant': {
        if (!item.text.trim()) break;
        flushSteps();
        out.push(`## Claude · ${stamp(item.ts)}`, '', item.text.trim(), '');
        break;
      }
      case 'tool':
        steps.push(item);
        break;
      case 'notice':
        if (item.level === 'error') {
          flushSteps();
          out.push(`> Error: ${item.text}`, '');
        }
        break;
      case 'result':
        flushSteps();
        if (!item.ok && item.errors.length) out.push(`> The turn failed: ${item.errors.join('; ')}`, '');
        break;
      default:
        break;
    }
  }
  flushSteps();

  return out.join('\n').replace(/\n{3,}/g, '\n\n').trimEnd() + '\n';
}

/** A file name for the download: the title in a safe form, dated. */
export function exportFileName(session: Pick<Session, 'title' | 'createdAt'>): string {
  const slug =
    session.title
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-+|-+$/g, '')
      .slice(0, 60) || 'session';
  return `${slug}-${new Date(session.createdAt).toISOString().slice(0, 10)}.md`;
}
