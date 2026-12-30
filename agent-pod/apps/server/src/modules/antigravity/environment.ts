import fsp from 'node:fs/promises';
import path from 'node:path';
import type {
  AgentInfo,
  ClaudeEnvironment,
  HookInfo,
  Id,
  McpServerInfo,
  SkillInfo,
  SlashCommandInfo,
} from '@pod/protocol';
import { readFrontMatter } from '../claude/front-matter.ts';
import { readHooks } from '../claude/environment.ts';
import { asRecord, clip } from '../claude/text.ts';

/** Built-in slash commands of the Antigravity desktop composer. */
export const ANTIGRAVITY_BUILTIN_COMMANDS: readonly SlashCommandInfo[] = [
  { name: 'goal', description: 'Set the goal the agent keeps working towards until complete', argumentHint: 'what to achieve', source: 'builtin' },
  { name: 'plan', description: 'Ask for a step-by-step plan before any work starts', source: 'builtin' },
  { name: 'compact', description: 'Compact the conversation context into a summary', source: 'builtin' },
  { name: 'schedule', description: 'Have the agent wake up later or run on a schedule', argumentHint: 'when', source: 'builtin' },
  { name: 'browser', description: 'Open the browser subagent on a web task', argumentHint: 'what to do', source: 'builtin' },
  { name: 'grill-me', description: 'Have the agent interview you to align on design decisions', source: 'builtin' },
  { name: 'teamwork-preview', description: 'Coordinate a team of autonomous agents on a large project', source: 'builtin' },
  { name: 'learn', description: 'Persist a lesson or correction for future tasks', argumentHint: 'what to remember', source: 'builtin' },
  { name: 'boost', description: 'Spend extra deep thinking, planning and verification effort', source: 'builtin' },
];

const BUILTIN_AGENTS: readonly AgentInfo[] = [
  { name: 'self', description: 'Inherits the parent agent configuration, tools and system prompt in a fresh context.', source: 'user' },
  { name: 'research', description: 'Read-only codebase and web research subagent for broad exploration.', source: 'user' },
  { name: 'image-generator', description: 'Generates or edits images from a brief and returns saved file paths.', source: 'user' },
];

const BUILTIN_TOOLS: readonly string[] = [
  'read_file',
  'write_file',
  'edit_file',
  'run_command',
  'manage_task',
  'ask_question',
  'search_web',
  'call_mcp_tool',
  'list_resources',
  'read_resource',
  'invoke_subagent',
  'define_subagent',
  'manage_subagents',
  'send_message',
  'schedule',
];

async function readJson(file: string): Promise<Record<string, unknown> | null> {
  try {
    const stat = await fsp.stat(file);
    if (!stat.isFile() || stat.size > 16 * 1024 * 1024) return null;
    return asRecord(JSON.parse(await fsp.readFile(file, 'utf8')));
  } catch {
    return null;
  }
}

async function isFile(file: string): Promise<boolean> {
  try {
    return (await fsp.stat(file)).isFile();
  } catch {
    return false;
  }
}

async function scanSkillsIn(skillsDir: string, source: SkillInfo['source']): Promise<SkillInfo[]> {
  let entries: string[] = [];
  try {
    entries = await fsp.readdir(skillsDir);
  } catch {
    return [];
  }
  const out: SkillInfo[] = [];
  for (const entry of entries) {
    const direct = path.join(skillsDir, entry, 'SKILL.md');
    try {
      const meta = readFrontMatter(await fsp.readFile(direct, 'utf8'));
      out.push({ name: meta.name ?? entry, description: clip(meta.description ?? '', 240), source });
    } catch {
      // Not a skill directory.
    }
  }
  return out;
}

async function scanPluginSkills(pluginsDir: string): Promise<SkillInfo[]> {
  let plugins: string[] = [];
  try {
    plugins = await fsp.readdir(pluginsDir);
  } catch {
    return [];
  }
  const out: SkillInfo[] = [];
  for (const plugin of plugins) {
    const rootSkill = path.join(pluginsDir, plugin, 'skills', 'SKILL.md');
    if (await isFile(rootSkill)) {
      try {
        const meta = readFrontMatter(await fsp.readFile(rootSkill, 'utf8'));
        out.push({ name: meta.name ?? plugin, description: clip(meta.description ?? '', 240), source: 'plugin' });
      } catch {
        // Unreadable.
      }
    }
    const nested = await scanSkillsIn(path.join(pluginsDir, plugin, 'skills'), 'plugin');
    out.push(...nested);
  }
  return out;
}

async function scanGeminiRuleFiles(homeDir: string, configDir: string, cwd: string | null): Promise<string[]> {
  const candidates: string[] = [
    path.join(configDir, 'GEMINI.md'),
    path.join(configDir, 'AGENTS.md'),
    path.join(homeDir, '.gemini', 'GEMINI.md'),
  ];
  if (cwd) {
    const chain: string[] = [];
    let dir = cwd;
    for (let depth = 0; depth < 6; depth += 1) {
      chain.unshift(path.join(dir, 'GEMINI.md'), path.join(dir, 'AGENTS.md'));
      const parent = path.dirname(dir);
      if (parent === dir || dir === homeDir) break;
      dir = parent;
    }
    candidates.push(...chain);
  }
  const seen = new Set<string>();
  const found: string[] = [];
  for (const file of candidates) {
    const resolved = path.resolve(file);
    if (seen.has(resolved)) continue;
    seen.add(resolved);
    if (await isFile(resolved)) found.push(resolved);
  }
  return found;
}

function dedupeByName<T extends { name: string }>(items: T[]): T[] {
  const seen = new Set<string>();
  const out: T[] = [];
  for (const item of items) {
    if (seen.has(item.name)) continue;
    seen.add(item.name);
    out.push(item);
  }
  return out;
}

/**
 * Inspect what Antigravity loads for a workspace: GEMINI.md / AGENTS.md rules,
 * user + builtin + plugin skills, MCP servers from `mcp_config.json`, hooks
 * from `hooks.json`, slash commands and built-in subagents.
 */
export async function scanAntigravityEnvironment(opts: {
  homeDir: string;
  agHomeDir: string;
  configDir: string;
  workspaceId: Id | null;
  cwd: string | null;
  running: boolean;
  activeModel?: string | null;
}): Promise<ClaudeEnvironment> {
  const { homeDir, agHomeDir, configDir, workspaceId, cwd, running, activeModel } = opts;
  const [mcpJson, hooksJson, userSkills, builtinSkills, pluginSkills, projectSkills, memoryFiles] = await Promise.all([
    readJson(path.join(configDir, 'mcp_config.json')),
    readJson(path.join(configDir, 'hooks.json')),
    scanSkillsIn(path.join(configDir, 'skills'), 'user'),
    scanSkillsIn(path.join(agHomeDir, 'builtin', 'skills'), 'user'),
    scanPluginSkills(path.join(configDir, 'plugins')),
    cwd ? scanSkillsIn(path.join(cwd, '.gemini', 'skills'), 'project') : Promise.resolve([]),
    scanGeminiRuleFiles(homeDir, configDir, cwd),
  ]);

  const rawServers = asRecord(mcpJson?.mcpServers);
  const mcpServers: McpServerInfo[] = Object.entries(rawServers)
    .filter(([, entry]) => asRecord(entry).disabled !== true)
    .map(([name]) => ({
      name,
      status: running ? 'connected' : 'configured',
      source: 'user',
    }))
    .sort((a, b) => a.name.localeCompare(b.name));

  const skills = dedupeByName([...projectSkills, ...userSkills, ...pluginSkills, ...builtinSkills]).sort((a, b) =>
    a.name.localeCompare(b.name),
  );

  const hooks: HookInfo[] = readHooks(hooksJson, 'user');
  const commands: SlashCommandInfo[] = [...ANTIGRAVITY_BUILTIN_COMMANDS];

  return {
    workspaceId,
    cwd: cwd ?? homeDir,
    source: running ? 'live' : 'disk',
    claudeVersion: null,
    model: activeModel ?? null,
    outputStyle: 'Antigravity Desktop',
    tools: [...BUILTIN_TOOLS],
    mcpServers,
    skills,
    agents: [...BUILTIN_AGENTS],
    plugins: [],
    hooks,
    memoryFiles,
    commands,
    updatedAt: Date.now(),
  };
}
