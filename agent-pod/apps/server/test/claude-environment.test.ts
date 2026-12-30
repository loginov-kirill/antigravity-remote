import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import {
  mergeEnvironment,
  readHooks,
  readPlugins,
  scanEnvironment,
  type LiveEnvironment,
} from '../src/modules/claude/environment.ts';
import { readFrontMatter } from '../src/modules/claude/front-matter.ts';

function write(file: string, text: string): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
}

describe('hooks in the settings files', () => {
  it('lists one entry per command, with its event and matcher', () => {
    const hooks = readHooks(
      {
        hooks: {
          PreToolUse: [
            { matcher: 'Bash', hooks: [{ type: 'command', command: 'guard.sh' }, { type: 'command', command: 'log.sh' }] },
          ],
          Stop: [{ hooks: [{ type: 'command', command: 'say done' }] }],
        },
      },
      'project',
    );
    expect(hooks).toEqual([
      { event: 'PreToolUse', matcher: 'Bash', command: 'guard.sh', source: 'project' },
      { event: 'PreToolUse', matcher: 'Bash', command: 'log.sh', source: 'project' },
      { event: 'Stop', matcher: null, command: 'say done', source: 'project' },
    ]);
  });

  it('ignores a file with no hooks and shapes it does not know', () => {
    expect(readHooks(null, 'user')).toEqual([]);
    expect(readHooks({ hooks: { PreToolUse: 'nonsense' } }, 'user')).toEqual([]);
    expect(readHooks({ hooks: { PreToolUse: [{ hooks: [{ type: 'command' }] }] } }, 'user')).toEqual([
      { event: 'PreToolUse', matcher: null, command: 'command', source: 'user' },
    ]);
  });
});

describe('plugins', () => {
  it('keeps the ones the settings turn on, with the installed version', () => {
    const plugins = readPlugins(
      { enabledPlugins: { 'a@market': true, 'b@market': false, 'c@market': true } },
      { plugins: { 'a@market': [{ version: '1.2.0' }] } },
    );
    expect(plugins).toEqual([
      { name: 'a@market', version: '1.2.0' },
      { name: 'c@market', version: null },
    ]);
  });
});

describe('scanning a workspace', () => {
  let home = '';
  let repo = '';

  beforeAll(async () => {
    home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-home-')));
    repo = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-work-')));
    write(path.join(home, '.claude', 'skills', 'vault', 'SKILL.md'), '---\nname: agy-vault\ndescription: Keeps keys\n---\nbody\n');
    write(path.join(home, '.claude', 'agents', 'planner.md'), '---\nname: planner\ndescription: Plans work\n---\n');
    write(path.join(home, '.claude', 'CLAUDE.md'), 'global rules\n');
    write(path.join(home, '.claude', 'settings.json'), JSON.stringify({ enabledPlugins: { 'boxes@mods': true } }));
    write(path.join(home, '.claude.json'), JSON.stringify({ mcpServers: { telegram: {}, todoist: {} } }));
    write(path.join(home, '.claude', 'plugins', 'installed_plugins.json'), JSON.stringify({ plugins: { 'boxes@mods': [{ version: '0.3.0' }] } }));
    write(path.join(repo, 'CLAUDE.md'), 'project rules\n');
    write(path.join(repo, '.mcp.json'), JSON.stringify({ mcpServers: { local: {} } }));
    write(path.join(repo, '.claude', 'skills', 'deploy', 'SKILL.md'), '---\ndescription: Ships it\n---\n');
    write(path.join(repo, '.claude', 'settings.json'), JSON.stringify({ hooks: { Stop: [{ hooks: [{ type: 'command', command: 'notify' }] }] } }));
    write(path.join(repo, '.claude', 'agents', 'notes.txt'), 'not an agent\n');
  });

  afterAll(() => {
    fs.rmSync(home, { recursive: true, force: true });
    fs.rmSync(repo, { recursive: true, force: true });
  });

  it('reads skills, agents, servers, plugins, hooks and memory files', async () => {
    const env = await scanEnvironment(home, repo);
    expect(env.skills).toEqual([
      { name: 'agy-vault', description: 'Keeps keys', source: 'user' },
      { name: 'deploy', description: 'Ships it', source: 'project' },
    ]);
    expect(env.agents).toEqual([{ name: 'planner', description: 'Plans work', source: 'user' }]);
    expect(env.mcpServers.map((server) => server.name)).toEqual(['local', 'telegram', 'todoist']);
    expect(env.mcpServers[0]).toEqual({ name: 'local', status: 'configured', source: 'project' });
    expect(env.plugins).toEqual([{ name: 'boxes@mods', version: '0.3.0' }]);
    expect(env.hooks).toEqual([{ event: 'Stop', matcher: null, command: 'notify', source: 'project' }]);
    expect(env.memoryFiles).toEqual([path.join(home, '.claude', 'CLAUDE.md'), path.join(repo, 'CLAUDE.md')]);
  });

  it('works for a folder that has no config of its own', async () => {
    const env = await scanEnvironment(home, null);
    expect(env.skills.map((skill) => skill.name)).toEqual(['agy-vault']);
    expect(env.mcpServers.map((server) => server.name)).toEqual(['telegram', 'todoist']);
    expect(env.memoryFiles).toEqual([path.join(home, '.claude', 'CLAUDE.md')]);
  });

  it('prefers what a running session reported and keeps the descriptions', async () => {
    const disk = await scanEnvironment(home, repo);
    const live: LiveEnvironment = {
      claudeVersion: '3.1.0',
      model: 'claude-opus-5',
      outputStyle: 'default',
      tools: ['Bash', 'Read', 'mcp__telegram__send'],
      mcpServers: [{ name: 'telegram', status: 'connected', source: 'user' }],
      skillNames: ['deploy', 'unknown-one'],
      agentNames: ['planner'],
      plugins: [{ name: 'boxes@mods', version: '0.3.0' }],
      updatedAt: 1000,
    };
    const merged = mergeEnvironment(disk, live);
    expect(merged.source).toBe('live');
    expect(merged.claudeVersion).toBe('3.1.0');
    expect(merged.mcpServers).toEqual([{ name: 'telegram', status: 'connected', source: 'user' }]);
    expect(merged.skills).toEqual([
      { name: 'deploy', description: 'Ships it', source: 'project' },
      { name: 'unknown-one', description: '', source: 'unknown' },
    ]);
    expect(merged.hooks).toHaveLength(1);
    expect(merged.updatedAt).toBe(1000);
  });

  it('falls back to the disk read when no session has run here', async () => {
    const merged = mergeEnvironment(await scanEnvironment(home, repo), null);
    expect(merged.source).toBe('disk');
    expect(merged.tools).toEqual([]);
    expect(merged.claudeVersion).toBeNull();
    expect(merged.skills).toHaveLength(2);
  });
});

describe('the front matter of a skill file', () => {
  it('reads plain values', () => {
    expect(readFrontMatter('---\nname: deploy\ndescription: Ships it\nargument-hint: <env>\n---\nbody')).toEqual({
      name: 'deploy',
      description: 'Ships it',
      argumentHint: '<env>',
    });
  });

  it('reads a folded block as one line', () => {
    const text = '---\nname: reels\ndescription: >-\n  First line of the text\n  and the second one.\n---\n';
    expect(readFrontMatter(text)).toEqual({ name: 'reels', description: 'First line of the text and the second one.' });
  });

  it('keeps the line breaks of a literal block', () => {
    const text = '---\ndescription: |\n  one\n  two\n---\n';
    expect(readFrontMatter(text).description).toBe('one\ntwo');
  });

  it('is empty without a header', () => {
    expect(readFrontMatter('# Just a heading\n')).toEqual({});
  });
});
