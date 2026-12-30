import os from 'node:os';
import path from 'node:path';
import { asRecord, asString, clip } from './text.ts';

const SUMMARY_MAX = 96;

/**
 * A path as a person would say it: relative to the workspace when inside it,
 * with the home directory shortened otherwise.
 */
export function displayPath(target: string, cwd: string, home: string = os.homedir()): string {
  if (!target) return target;
  if (!path.isAbsolute(target)) return target.split(path.sep).join('/');
  const relative = path.relative(cwd, target);
  if (relative === '') return '.';
  if (!relative.startsWith('..') && !path.isAbsolute(relative)) return relative.split(path.sep).join('/');
  if (home && (target === home || target.startsWith(home + path.sep))) {
    return `~${target.slice(home.length).split(path.sep).join('/')}`;
  }
  return target;
}

function oneLine(text: string, max = SUMMARY_MAX): string {
  const first = text.split('\n').find((line) => line.trim()) ?? '';
  const flat = first.replace(/\s+/g, ' ').trim();
  const more = text.trim().includes('\n') && flat.length < max ? ' ...' : '';
  return clip(flat, max) + more;
}

/** "create_issue" and "createIssue" both read as "create issue". */
function humanize(name: string): string {
  return name
    .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
    .replace(/[_-]+/g, ' ')
    .trim()
    .toLowerCase();
}

function firstShortString(input: Record<string, unknown>): string | null {
  for (const key of ['description', 'title', 'name', 'query', 'path', 'file_path', 'url', 'command', 'prompt', 'text']) {
    const value = asString(input[key]);
    if (value && value.trim()) return oneLine(value, 60);
  }
  for (const value of Object.values(input)) {
    if (typeof value === 'string' && value.trim() && value.length <= 200) return oneLine(value, 60);
  }
  return null;
}

function shortUrl(url: string): string {
  try {
    const parsed = new URL(url);
    const tail = parsed.pathname === '/' ? '' : parsed.pathname;
    return clip(`${parsed.host}${tail}`, 70);
  } catch {
    return clip(url, 70);
  }
}

export function isAgentTool(name: string): boolean {
  return name === 'Task' || name === 'Agent';
}

/** Tools after which the working tree may differ, so the git summary is worth refreshing. */
export function isFileChangingTool(name: string): boolean {
  return name === 'Edit' || name === 'MultiEdit' || name === 'Write' || name === 'NotebookEdit' || name === 'Bash';
}

export function isDiffTool(name: string): boolean {
  return name === 'Edit' || name === 'MultiEdit' || name === 'Write' || name === 'NotebookEdit';
}

/** One line a person can read for a tool call, for example "Run npm test" or "Edit src/app.ts". */
export function summarizeTool(name: string, rawInput: unknown, cwd: string): string {
  const input = asRecord(rawInput);
  const file = (key: string): string | null => {
    const value = asString(input[key]);
    return value ? displayPath(value, cwd) : null;
  };

  switch (name) {
    case 'Bash': {
      const command = asString(input.command);
      const background = input.run_in_background === true ? ' (background)' : '';
      return command ? `Run ${oneLine(command, SUMMARY_MAX - 4)}${background}` : 'Run a command';
    }
    case 'BashOutput':
    case 'TaskOutput':
      return 'Read background output';
    case 'KillShell':
    case 'KillBash':
    case 'TaskStop':
      return 'Stop a background task';
    case 'Read': {
      const target = file('file_path');
      return target ? `Read ${target}` : 'Read a file';
    }
    case 'Edit':
    case 'MultiEdit': {
      const target = file('file_path');
      return target ? `Edit ${target}` : 'Edit a file';
    }
    case 'Write': {
      const target = file('file_path');
      return target ? `Write ${target}` : 'Write a file';
    }
    case 'NotebookEdit': {
      const target = file('notebook_path');
      return target ? `Edit notebook ${target}` : 'Edit a notebook';
    }
    case 'Glob': {
      const pattern = asString(input.pattern);
      const where = file('path');
      return pattern ? `Find files matching ${clip(pattern, 60)}${where ? ` in ${where}` : ''}` : 'Find files';
    }
    case 'Grep': {
      const pattern = asString(input.pattern);
      const where = file('path') ?? asString(input.glob);
      return pattern ? `Search for ${clip(pattern, 60)}${where ? ` in ${where}` : ''}` : 'Search the code';
    }
    case 'LS': {
      const target = file('path');
      return target ? `List ${target}` : 'List files';
    }
    case 'Task':
    case 'Agent': {
      const description = asString(input.description) ?? asString(input.subagent_type);
      return description ? `Agent: ${oneLine(description, 80)}` : 'Agent';
    }
    case 'WebFetch': {
      const url = asString(input.url);
      return url ? `Fetch ${shortUrl(url)}` : 'Fetch a web page';
    }
    case 'WebSearch': {
      const query = asString(input.query);
      return query ? `Search the web for ${clip(query, 70)}` : 'Search the web';
    }
    case 'TodoWrite': {
      const todos = Array.isArray(input.todos) ? input.todos : [];
      const active = todos.map(asRecord).find((todo) => todo.status === 'in_progress');
      const label = active ? (asString(active.activeForm) ?? asString(active.content)) : null;
      return label ? `Update the task list: ${oneLine(label, 60)}` : `Update the task list (${todos.length} items)`;
    }
    case 'TaskCreate': {
      const subject = asString(input.subject) ?? asString(input.description);
      return subject ? `Add task: ${oneLine(subject, 70)}` : 'Add a task';
    }
    case 'TaskUpdate':
      return 'Update a task';
    case 'TaskList':
    case 'TaskGet':
      return 'Check the task list';
    case 'AskUserQuestion': {
      const first = Array.isArray(input.questions) ? asString(asRecord(input.questions[0]).question) : null;
      return first ? `Ask: ${oneLine(first, 80)}` : 'Ask a question';
    }
    case 'ExitPlanMode':
      return 'Present the plan';
    case 'EnterPlanMode':
      return 'Switch to plan mode';
    case 'Skill': {
      const skill = asString(input.skill) ?? asString(input.command);
      return skill ? `Use the ${skill} skill` : 'Use a skill';
    }
    case 'SlashCommand': {
      const command = asString(input.command);
      return command ? `Run ${oneLine(command, 70)}` : 'Run a slash command';
    }
    case 'ToolSearch': {
      const query = asString(input.query);
      return query ? `Look up tools: ${clip(query, 60)}` : 'Look up tools';
    }
    case 'ListMcpResourcesTool':
      return 'List MCP resources';
    case 'ReadMcpResourceTool': {
      const uri = asString(input.uri);
      return uri ? `Read MCP resource ${clip(uri, 60)}` : 'Read an MCP resource';
    }
    case 'Monitor': {
      const what = asString(input.description) ?? asString(input.command);
      return what ? `Watch: ${oneLine(what, 70)}` : 'Watch a background task';
    }
    case 'SendMessage': {
      const to = asString(input.to);
      return to ? `Message ${clip(to, 40)}` : 'Send a message';
    }
    case 'EnterWorktree':
      return 'Enter a worktree';
    case 'ExitWorktree':
      return 'Leave the worktree';
    default:
      break;
  }

  // MCP tools are named mcp__<server>__<tool>.
  const mcp = /^mcp__(.+?)__(.+)$/.exec(name);
  if (mcp) {
    const detail = firstShortString(input);
    const base = `${humanize(mcp[1] as string)}: ${humanize(mcp[2] as string)}`;
    return clip(detail ? `${base} (${detail})` : base, SUMMARY_MAX);
  }

  const detail = firstShortString(input);
  const base = humanize(name) || name;
  const label = base.charAt(0).toUpperCase() + base.slice(1);
  return clip(detail ? `${label}: ${detail}` : label, SUMMARY_MAX);
}
