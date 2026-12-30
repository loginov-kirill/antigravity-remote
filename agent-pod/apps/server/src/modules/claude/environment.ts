import fsp from 'node:fs/promises';
import path from 'node:path';
import type {
  AgentInfo,
  ClaudeEnvironment,
  HookInfo,
  McpServerInfo,
  PluginInfo,
  SkillInfo,
} from '@pod/protocol';
import { readFrontMatter } from './front-matter.ts';
import { asRecord, clip } from './text.ts';

/** Everything a disk read can tell. The live parts of the environment come from a running session. */
export type DiskEnvironment = Pick<
  ClaudeEnvironment,
  'mcpServers' | 'skills' | 'agents' | 'plugins' | 'hooks' | 'memoryFiles'
>;

/** What one `system/init` message says about the workspace it runs in. */
export interface LiveEnvironment {
  claudeVersion: string;
  model: string;
  outputStyle: string;
  tools: string[];
  mcpServers: McpServerInfo[];
  /** Skill names only; descriptions come from the disk read. */
  skillNames: string[];
  /** Subagent names only, same as the skills. */
  agentNames: string[];
  plugins: PluginInfo[];
  updatedAt: number;
}

type Scope = 'user' | 'project';

const MAX_JSON_BYTES = 32 * 1024 * 1024;

async function readJson(file: string): Promise<Record<string, unknown> | null> {
  try {
    const stat = await fsp.stat(file);
    if (!stat.isFile() || stat.size > MAX_JSON_BYTES) return null;
    return asRecord(JSON.parse(await fsp.readFile(file, 'utf8')));
  } catch {
    // Missing, unreadable or not JSON: nothing to report.
    return null;
  }
}

async function exists(file: string): Promise<boolean> {
  try {
    return (await fsp.stat(file)).isFile();
  } catch {
    return false;
  }
}

async function scanSkills(root: string, source: Scope): Promise<SkillInfo[]> {
  let entries: string[] = [];
  try {
    entries = await fsp.readdir(path.join(root, 'skills'));
  } catch {
    return [];
  }
  const skills: SkillInfo[] = [];
  for (const entry of entries) {
    const file = path.join(root, 'skills', entry, 'SKILL.md');
    try {
      const meta = readFrontMatter(await fsp.readFile(file, 'utf8'));
      skills.push({ name: meta.name ?? entry, description: clip(meta.description ?? '', 240), source });
    } catch {
      // Not a skill folder.
    }
  }
  return skills;
}

async function scanAgents(root: string, source: Scope): Promise<AgentInfo[]> {
  let entries: string[] = [];
  try {
    entries = await fsp.readdir(path.join(root, 'agents'));
  } catch {
    return [];
  }
  const agents: AgentInfo[] = [];
  for (const entry of entries) {
    if (!entry.endsWith('.md')) continue;
    try {
      const meta = readFrontMatter(await fsp.readFile(path.join(root, 'agents', entry), 'utf8'));
      agents.push({
        name: meta.name ?? path.basename(entry, '.md'),
        description: clip(meta.description ?? '', 240),
        source,
      });
    } catch {
      // Unreadable: not listed.
    }
  }
  return agents;
}

/** `hooks` in a settings file: one array of matchers per event, each with its commands. */
export function readHooks(settings: Record<string, unknown> | null, source: HookInfo['source']): HookInfo[] {
  const hooks = asRecord(settings?.hooks);
  const out: HookInfo[] = [];
  for (const [event, raw] of Object.entries(hooks)) {
    if (!Array.isArray(raw)) continue;
    for (const entry of raw) {
      const group = asRecord(entry);
      const matcher = typeof group.matcher === 'string' && group.matcher ? group.matcher : null;
      const commands = Array.isArray(group.hooks) ? group.hooks : [];
      for (const command of commands) {
        const one = asRecord(command);
        const text = typeof one.command === 'string' ? one.command : typeof one.type === 'string' ? one.type : '';
        if (!text) continue;
        out.push({ event, matcher, command: clip(text, 200), source });
      }
    }
  }
  return out;
}

/** Servers named in a config file, under `mcpServers`. */
function readMcpServers(config: Record<string, unknown> | null, source: string): McpServerInfo[] {
  const servers = asRecord(config?.mcpServers);
  return Object.keys(servers).map((name) => ({ name, status: 'configured', source }));
}

/** Plugins the user settings enable, with the version of the copy on disk. */
export function readPlugins(
  settings: Record<string, unknown> | null,
  installed: Record<string, unknown> | null,
): PluginInfo[] {
  const enabled = asRecord(settings?.enabledPlugins);
  const copies = asRecord(installed?.plugins);
  const out: PluginInfo[] = [];
  for (const [name, on] of Object.entries(enabled)) {
    if (on !== true) continue;
    const entries = copies[name];
    const first = Array.isArray(entries) ? asRecord(entries[0]) : {};
    out.push({ name, version: typeof first.version === 'string' ? first.version : null });
  }
  return out;
}

/** CLAUDE.md files Claude Code reads for this folder: the user's, the folder's and its parents'. */
async function scanMemoryFiles(homeDir: string, cwd: string | null): Promise<string[]> {
  const candidates: string[] = [path.join(homeDir, '.claude', 'CLAUDE.md')];
  if (cwd) {
    let dir = cwd;
    for (let depth = 0; depth < 6; depth += 1) {
      candidates.push(path.join(dir, 'CLAUDE.md'), path.join(dir, 'CLAUDE.local.md'));
      const parent = path.dirname(dir);
      if (parent === dir || dir === homeDir) break;
      dir = parent;
    }
  }
  const found: string[] = [];
  for (const file of candidates) {
    if (await exists(file)) found.push(file);
  }
  return found;
}

function dedupe<T>(items: T[], key: (item: T) => string): T[] {
  const seen = new Map<string, T>();
  for (const item of items) {
    const id = key(item);
    if (!seen.has(id)) seen.set(id, item);
  }
  return [...seen.values()];
}

/**
 * What the config files on disk declare for a workspace. Correct without a
 * running session, which is the point: the panel has something to show before
 * the first turn.
 */
export async function scanEnvironment(homeDir: string, cwd: string | null): Promise<DiskEnvironment> {
  const userRoot = path.join(homeDir, '.claude');
  const projectRoot = cwd ? path.join(cwd, '.claude') : null;

  const [userSettings, projectSettings, localSettings, installedPlugins, userMcp, projectMcp] = await Promise.all([
    readJson(path.join(userRoot, 'settings.json')),
    projectRoot ? readJson(path.join(projectRoot, 'settings.json')) : Promise.resolve(null),
    projectRoot ? readJson(path.join(projectRoot, 'settings.local.json')) : Promise.resolve(null),
    readJson(path.join(userRoot, 'plugins', 'installed_plugins.json')),
    readJson(path.join(homeDir, '.claude.json')),
    cwd ? readJson(path.join(cwd, '.mcp.json')) : Promise.resolve(null),
  ]);

  const [userSkills, projectSkills, userAgents, projectAgents, memoryFiles] = await Promise.all([
    scanSkills(userRoot, 'user'),
    projectRoot ? scanSkills(projectRoot, 'project') : Promise.resolve([]),
    scanAgents(userRoot, 'user'),
    projectRoot ? scanAgents(projectRoot, 'project') : Promise.resolve([]),
    scanMemoryFiles(homeDir, cwd),
  ]);

  return {
    mcpServers: dedupe([...readMcpServers(projectMcp, 'project'), ...readMcpServers(userMcp, 'user')], (s) => s.name),
    skills: dedupe([...projectSkills, ...userSkills], (s) => s.name).sort((a, b) => a.name.localeCompare(b.name)),
    agents: dedupe([...projectAgents, ...userAgents], (a) => a.name).sort((a, b) => a.name.localeCompare(b.name)),
    plugins: readPlugins(userSettings, installedPlugins),
    hooks: [
      ...readHooks(userSettings, 'user'),
      ...readHooks(projectSettings, 'project'),
      ...readHooks(localSettings, 'local'),
    ],
    memoryFiles,
  };
}

/**
 * The live lists win where they exist: a running process knows which servers
 * actually connected and which plugins loaded. The disk read fills in the
 * descriptions, the hooks and the memory files, which `init` does not carry.
 */
export function mergeEnvironment(disk: DiskEnvironment, live: LiveEnvironment | null): Omit<ClaudeEnvironment, 'workspaceId' | 'cwd' | 'commands'> {
  if (!live) {
    return {
      source: 'disk',
      claudeVersion: null,
      model: null,
      outputStyle: null,
      tools: [],
      ...disk,
      updatedAt: Date.now(),
    };
  }
  const describedSkill = new Map(disk.skills.map((skill) => [skill.name, skill]));
  const describedAgent = new Map(disk.agents.map((agent) => [agent.name, agent]));
  return {
    source: 'live',
    claudeVersion: live.claudeVersion,
    model: live.model,
    outputStyle: live.outputStyle,
    tools: live.tools,
    mcpServers: live.mcpServers,
    skills: live.skillNames
      .map((name) => describedSkill.get(name) ?? { name, description: '', source: 'unknown' as const })
      .sort((a, b) => a.name.localeCompare(b.name)),
    agents: live.agentNames
      .map((name) => describedAgent.get(name) ?? { name, description: '', source: 'unknown' as const })
      .sort((a, b) => a.name.localeCompare(b.name)),
    plugins: live.plugins,
    hooks: disk.hooks,
    memoryFiles: disk.memoryFiles,
    updatedAt: live.updatedAt,
  };
}
