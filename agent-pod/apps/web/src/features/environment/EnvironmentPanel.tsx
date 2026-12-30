import { memo, useEffect, useState, type ReactNode } from 'react';
import clsx from 'clsx';
import { ChevronRight, Orbit, RefreshCw, TriangleAlert } from 'lucide-react';
import type { ClaudeEnvironment, Id, SessionEngine } from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { useAsync } from '../../lib/hooks.ts';
import { modelLabel } from '../../lib/models.ts';
import { useData } from '../../state/store.ts';
import { useUi } from '../../state/ui.ts';
import './environment.css';

/** The groups of the panel, in the order they appear. */
type GroupId = 'skills' | 'mcp' | 'agents' | 'plugins' | 'hooks' | 'commands' | 'memory' | 'tools';

interface GroupProps {
  id: GroupId;
  title: string;
  count: number;
  open: boolean;
  onToggle(id: GroupId): void;
  children: ReactNode;
  /** Shown instead of the list when the group is empty. */
  empty: string;
}

const Group = memo(function Group({ id, title, count, open, onToggle, children, empty }: GroupProps) {
  return (
    <section className="env-group">
      <button
        type="button"
        className="env-group-head"
        aria-expanded={open}
        onClick={() => onToggle(id)}
      >
        <ChevronRight size={12} className={clsx('env-caret', open && 'env-caret-open')} aria-hidden="true" />
        <span className="env-group-title">{title}</span>
        <span className="count">{count}</span>
      </button>
      {open ? <div className="env-group-body">{count === 0 ? <p className="env-empty">{empty}</p> : children}</div> : null}
    </section>
  );
});

/** A short word for where something comes from, as a tinted pill. */
const SourcePill = memo(function SourcePill({ source }: { source: string | null }) {
  if (!source) return null;
  return <span className={clsx('env-pill', `env-pill-${source.replace(/[^a-z]/gi, '').toLowerCase()}`)}>{source}</span>;
});

function EnvironmentPanelInner({ workspaceId }: { workspaceId: Id }) {
  const path = useData((s) => s.workspaces[workspaceId]?.path ?? '');
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const sessionEngine = useData((s) => (selectedSessionId ? (s.sessions[selectedSessionId]?.engine ?? 'claude') : 'claude'));
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const [engine, setEngine] = useState<SessionEngine>(sessionEngine);
  useEffect(() => {
    setEngine(sessionEngine);
  }, [sessionEngine]);

  const [open, setOpen] = useState<Record<GroupId, boolean>>({
    skills: true,
    mcp: true,
    agents: false,
    plugins: false,
    hooks: false,
    commands: false,
    memory: false,
    tools: false,
  });
  const toggle = (id: GroupId) => setOpen((state) => ({ ...state, [id]: !state[id] }));
  const { data, error, loading, reload } = useAsync<ClaudeEnvironment>(
    () => (engine === 'antigravity' ? api.antigravity.environment(workspaceId) : api.claude.environment(workspaceId)),
    [workspaceId, engine],
  );

  if (error && !data) {
    return (
      <div className="empty-state">
        <TriangleAlert aria-hidden="true" />
        <div>{error}</div>
      </div>
    );
  }
  if (!data) return <div className="env-root env-loading">{loading ? 'Reading the setup' : ''}</div>;

  const live = data.source === 'live';
  const isAg = engine === 'antigravity';
  return (
    <div className="env-root">
      <header className="env-bar">
        <div className="env-bar-main truncate" title={data.cwd || path}>
          <span className={clsx('dot', live ? 'env-dot-live' : 'env-dot-disk')} aria-hidden="true" />
          {isAg ? 'Antigravity' : live ? `Claude Code ${data.claudeVersion ?? ''}`.trim() : 'From the config files'}
          {data.model ? <span className="env-bar-sub truncate">{modelLabel(data.model)}</span> : null}
        </div>
        {antigravityFound ? (
          <div className="env-engines" role="group" aria-label="Agent harness">
            <button
              type="button"
              className={clsx('env-engine-btn', !isAg && 'active')}
              aria-pressed={!isAg}
              onClick={() => setEngine('claude')}
            >
              Claude
            </button>
            <button
              type="button"
              className={clsx('env-engine-btn', isAg && 'active')}
              aria-pressed={isAg}
              onClick={() => setEngine('antigravity')}
            >
              <Orbit size={11} aria-hidden="true" />
              AGY
            </button>
          </div>
        ) : null}
        <button type="button" className="icon-btn sm" title="Read again" aria-label="Read again" onClick={reload}>
          <RefreshCw size={13} className={clsx(loading && 'env-spin')} />
        </button>
      </header>

      <div className="env-scroll">
        {!live && !isAg ? (
          <p className="env-note">
            No session has run here yet. These are the skills, servers and hooks the files on disk declare; a running
            session reports what actually loaded.
          </p>
        ) : null}

        <Group id="skills" title="Skills" count={data.skills.length} open={open.skills} onToggle={toggle} empty="No skills for this folder.">
          <ul className="env-list">
            {data.skills.map((skill) => (
              <li key={skill.name} className="env-item">
                <div className="env-item-head">
                  <span className="env-name mono truncate">{skill.name}</span>
                  <SourcePill source={skill.source === 'unknown' ? null : skill.source} />
                </div>
                {skill.description ? <p className="env-desc">{skill.description}</p> : null}
              </li>
            ))}
          </ul>
        </Group>

        <Group id="mcp" title="MCP servers" count={data.mcpServers.length} open={open.mcp} onToggle={toggle} empty="No MCP servers configured.">
          <ul className="env-list">
            {data.mcpServers.map((server) => (
              <li key={server.name} className="env-item">
                <div className="env-item-head">
                  <span
                    className={clsx('dot', server.status === 'connected' ? 'env-dot-live' : server.status === 'failed' ? 'env-dot-failed' : 'env-dot-disk')}
                    aria-hidden="true"
                  />
                  <span className="env-name mono truncate">{server.name}</span>
                  <span className="env-status">{server.status}</span>
                  <SourcePill source={server.source} />
                </div>
              </li>
            ))}
          </ul>
        </Group>

        <Group id="agents" title="Subagents" count={data.agents.length} open={open.agents} onToggle={toggle} empty="No subagents defined.">
          <ul className="env-list">
            {data.agents.map((agent) => (
              <li key={agent.name} className="env-item">
                <div className="env-item-head">
                  <span className="env-name mono truncate">{agent.name}</span>
                  <SourcePill source={agent.source === 'unknown' ? null : agent.source} />
                </div>
                {agent.description ? <p className="env-desc">{agent.description}</p> : null}
              </li>
            ))}
          </ul>
        </Group>

        <Group id="plugins" title="Plugins" count={data.plugins.length} open={open.plugins} onToggle={toggle} empty="No plugins enabled.">
          <ul className="env-list">
            {data.plugins.map((plugin) => (
              <li key={plugin.name} className="env-item">
                <div className="env-item-head">
                  <span className="env-name mono truncate">{plugin.name}</span>
                  {plugin.version ? <span className="env-status mono">{plugin.version}</span> : null}
                </div>
              </li>
            ))}
          </ul>
        </Group>

        <Group id="hooks" title="Hooks" count={data.hooks.length} open={open.hooks} onToggle={toggle} empty="No hooks configured.">
          <ul className="env-list">
            {data.hooks.map((hook, index) => (
              <li key={`${hook.event}-${index}`} className="env-item">
                <div className="env-item-head">
                  <span className="env-name truncate">{hook.event}</span>
                  {hook.matcher ? <span className="env-status mono truncate">{hook.matcher}</span> : null}
                  <SourcePill source={hook.source === 'unknown' ? null : hook.source} />
                </div>
                <p className="env-desc mono">{hook.command}</p>
              </li>
            ))}
          </ul>
        </Group>

        <Group id="commands" title="Commands" count={data.commands.length} open={open.commands} onToggle={toggle} empty="No commands found.">
          <ul className="env-list">
            {data.commands.map((command) => (
              <li key={command.name} className="env-item">
                <div className="env-item-head">
                  <span className="env-name mono truncate">/{command.name}</span>
                  <SourcePill source={command.source ?? null} />
                </div>
                {command.description ? <p className="env-desc">{command.description}</p> : null}
              </li>
            ))}
          </ul>
        </Group>

        <Group
          id="memory"
          title={isAg ? 'Rule files' : 'Memory files'}
          count={data.memoryFiles.length}
          open={open.memory}
          onToggle={toggle}
          empty={isAg ? 'No GEMINI.md or AGENTS.md in effect.' : 'No CLAUDE.md in effect.'}
        >
          <ul className="env-list">
            {data.memoryFiles.map((file) => (
              <li key={file} className="env-item">
                <span className="env-name mono env-path truncate" title={file}>
                  {file}
                </span>
              </li>
            ))}
          </ul>
        </Group>

        <Group id="tools" title="Tools" count={data.tools.length} open={open.tools} onToggle={toggle} empty="Known once a session has run here.">
          <div className="env-tools">
            {data.tools.map((tool) => (
              <span key={tool} className="chip env-tool mono">
                {tool}
              </span>
            ))}
          </div>
        </Group>
      </div>
    </div>
  );
}

/** Everything Claude Code loads in this workspace: skills, servers, plugins, hooks and memory. */
export const EnvironmentPanel = memo(EnvironmentPanelInner);
